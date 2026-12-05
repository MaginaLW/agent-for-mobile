#Requires -Version 7

function Get-ExecutorProfile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('gateway')][string]$Executor,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$ScriptsRoot
    )

    [pscustomobject]@{
        Name = 'gateway'
        McpConfigPath = Join-Path $RepoRoot 'configs\gateway-mcp.json'
        PreamblePath = Join-Path $ScriptsRoot 'prompts\gateway-executor-preamble.md'
        AllowedTools = 'mcp__gateway'
        RequiresGatewayConfig = $true
        RequiresPortForward = $true
    }
}

function Get-GatewayDevicePort {
    return 8848
}

function Get-GatewayPreflightPort {
    return 8848
}

function ConvertTo-GatewayRedactedEndpointText {
    param(
        [AllowNull()][AllowEmptyString()][string]$Text = ''
    )

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    return [regex]::Replace(
        $Text,
        '(?<![0-9.])(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}:\d{1,5}(?!\d)',
        '<wireless-endpoint>'
    )
}

function Assert-GatewayValidSerial {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Serial
    )

    if ([string]::IsNullOrWhiteSpace($Serial)) {
        throw '设备序列号（-Serial）不能为空或空白。'
    }
    if ($Serial -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z' -or
        $Serial.Contains('..', [StringComparison]::Ordinal)) {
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
        $socketPort = 0
        if (-not [int]::TryParse($Matches['port'], [ref]$socketPort) -or
            $socketPort -lt 1 -or $socketPort -gt 65535) {
            throw 'ADB_SERVER_SOCKET 端口无效，已 fail-closed 拒绝。'
        }
    }

    $adbAddr = [Environment]::GetEnvironmentVariable('ANDROID_ADB_SERVER_ADDRESS', [EnvironmentVariableTarget]::Process)
    if (-not [string]::IsNullOrEmpty($adbAddr)) {
        if ($adbAddr -cne '127.0.0.1' -and $adbAddr -cne 'localhost') {
            throw 'ANDROID_ADB_SERVER_ADDRESS 指向非本地回环地址，已 fail-closed 拒绝。'
        }
    }
}

function Get-GatewayTransportType {
    param([AllowNull()][AllowEmptyString()][string]$Serial = '')

    if ([string]::IsNullOrWhiteSpace($Serial)) { return 'default' }
    if ($Serial -cmatch '\A(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}:\d{1,5}\z' -or
        $Serial.Contains('._adb-tls-connect._tcp', [StringComparison]::OrdinalIgnoreCase)) {
        return 'wireless'
    }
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
        $validSerial = Assert-GatewayValidSerial -Serial $Serial
        $cmdArgs.Add('-s')
        $cmdArgs.Add($validSerial)
    }
    foreach ($arg in $Arguments) {
        $cmdArgs.Add($arg)
    }

    $stdoutLines = [Collections.Generic.List[string]]::new()
    $stderrLines = [Collections.Generic.List[string]]::new()
    $global:LASTEXITCODE = 0
    $PSNativeCommandUseErrorActionPreference = $false
    $ErrorActionPreference = 'Continue'
    $raw = @()
    $exitCode = 0
    try {
        $raw = @(& $AdbCommand @cmdArgs 2>&1)
        $exitCode = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
    }
    catch {
        $errMsg = $_.Exception.Message
        if (-not [string]::IsNullOrWhiteSpace($errMsg)) {
            $stderrLines.Add($errMsg)
        }
        $exitCode = if ($LASTEXITCODE -is [int] -and $LASTEXITCODE -ne 0) { [int]$LASTEXITCODE } else { 127 }
    }
    foreach ($item in $raw) {
        if ($item -is [Management.Automation.ErrorRecord]) {
            $stderrLines.Add("$($item.ToString())")
        }
        else {
            $stdoutLines.Add("$item")
        }
    }
    $stdoutArr = @($stdoutLines.ToArray())
    $stderrArr = @($stderrLines.ToArray())
    $combinedArr = @($stdoutArr + $stderrArr)
    return [pscustomobject]@{
        ExitCode    = $exitCode
        StdoutLines = $stdoutArr
        StderrLines = $stderrArr
        Stdout      = ($stdoutArr -join "`n")
        Stderr      = ($stderrArr -join "`n")
        Combined    = ($combinedArr -join "`n")
    }
}

function Resolve-GatewayAdbDeviceTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AdbCommand,
        [AllowEmptyString()][string]$Serial = '',
        [switch]$HasExplicitSerial
    )

    if ($PSBoundParameters.ContainsKey('Serial') -and -not $PSBoundParameters.ContainsKey('HasExplicitSerial')) {
        $HasExplicitSerial = $true
    }
    $explicitMode = $HasExplicitSerial -or (-not [string]::IsNullOrEmpty($Serial))
    if ($explicitMode) {
        $Serial = Assert-GatewayValidSerial -Serial $Serial
    }

    if (-not (Get-Command $AdbCommand -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{
            Ok      = $false
            Status  = 'adb_missing'
            Serial  = ''
            Devices = @()
            Message = 'adb 不在 PATH'
        }
    }

    if ($explicitMode) {
        $stateRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments @('get-state')
        $effectiveLines = @($stateRes.StdoutLines |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^\*\s*daemon\b' } |
            ForEach-Object { $_.Trim() })
        $deviceState = if ($effectiveLines.Count -gt 0) { [string]$effectiveLines[$effectiveLines.Count - 1] } else { '' }
        if ($stateRes.ExitCode -eq 0 -and $deviceState -ceq 'device') {
            return [pscustomobject]@{
                Ok      = $true
                Status  = 'ok'
                Serial  = $Serial
                Devices = @($Serial)
                Message = ''
            }
        }
        $diagState = if ($deviceState -cin @('offline', 'unauthorized', 'recovery', 'sideload', 'authorizing', 'connecting')) {
            $deviceState
        }
        elseif ($stateRes.Combined -match '(?i)unauthorized') { 'unauthorized' }
        elseif ($stateRes.Combined -match '(?i)offline') { 'offline' }
        elseif ($stateRes.Combined -match '(?i)not found') { 'not found' }
        elseif (-not [string]::IsNullOrWhiteSpace($deviceState)) { $deviceState }
        else {
            $errTail = @($stateRes.StderrLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^\*\s*daemon\b' }) | Select-Object -Last 1
            if ($errTail) { ConvertTo-GatewayRedactedEndpointText -Text $errTail.Trim() } else { "exit-$($stateRes.ExitCode)" }
        }
        $safeLabel = ConvertTo-GatewayRedactedEndpointText -Text $Serial
        return [pscustomobject]@{
            Ok      = $false
            Status  = 'device_unavailable'
            Serial  = ''
            Devices = @()
            Message = "无已授权设备（serial=$safeLabel，adb get-state → $diagState）"
        }
    }

    $devicesRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Arguments @('devices')
    $headerIdx = -1
    for ($i = 0; $i -lt $devicesRes.StdoutLines.Count; $i++) {
        $line = ([string]$devicesRes.StdoutLines[$i]).Trim()
        if ($line -ceq 'List of devices attached') {
            $headerIdx = $i
            break
        }
    }
    if ($devicesRes.ExitCode -ne 0 -or $headerIdx -lt 0) {
        return [pscustomobject]@{
            Ok      = $false
            Status  = 'device_unavailable'
            Serial  = ''
            Devices = @()
            Message = "adb devices 查询失败或输出缺少 List of devices attached（exit=$($devicesRes.ExitCode)），已 fail-closed 中止。"
        }
    }

    $onlineDevices = [Collections.Generic.List[string]]::new()
    $otherStates = [Collections.Generic.List[string]]::new()
    for ($i = $headerIdx + 1; $i -lt $devicesRes.StdoutLines.Count; $i++) {
        $rawLine = [string]$devicesRes.StdoutLines[$i]
        if ([string]::IsNullOrWhiteSpace($rawLine) -or $rawLine -match '^\*\s*daemon\b') { continue }
        $trimmedLine = $rawLine.Trim()
        if ($trimmedLine -match '^([^\s]+)\s+([^\s]+)$') {
            $devSerial = [string]$Matches[1]
            $devState = [string]$Matches[2]
            if ($devState -ceq 'device') {
                $onlineDevices.Add($devSerial)
            }
            else {
                $safeOther = ConvertTo-GatewayRedactedEndpointText -Text $devSerial
                $otherStates.Add("$safeOther($devState)")
            }
        }
    }

    if ($onlineDevices.Count -ge 2) {
        $safeList = (@($onlineDevices.ToArray() | ForEach-Object { ConvertTo-GatewayRedactedEndpointText -Text $_ }) -join ', ')
        return [pscustomobject]@{
            Ok      = $false
            Status  = 'multiple_devices'
            Serial  = ''
            Devices = @($onlineDevices.ToArray())
            Message = "检测到 $($onlineDevices.Count) 台在线 adb 设备（$safeList），请显式传入 -Serial 指定唯一目标设备。"
        }
    }
    if ($onlineDevices.Count -eq 0) {
        $detail = if ($otherStates.Count -gt 0) { "；已发现非就绪条目：$($otherStates -join ', ')" } else { '' }
        return [pscustomobject]@{
            Ok      = $false
            Status  = 'device_unavailable'
            Serial  = ''
            Devices = @()
            Message = "无已授权在线设备（adb devices 在线数=0${detail}）"
        }
    }

    $resolvedSerial = Assert-GatewayValidSerial -Serial $onlineDevices[0]
    return [pscustomobject]@{
        Ok      = $true
        Status  = 'ok'
        Serial  = $resolvedSerial
        Devices = @($resolvedSerial)
        Message = ''
    }
}

function Get-GatewayLogicalDeviceIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AdbCommand,
        [AllowEmptyString()][string]$Serial = '',
        [AllowEmptyString()][string]$DeviceModel = ''
    )

    $transportType = Get-GatewayTransportType -Serial $Serial
    $hwSerial = ''
    $propRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments @('shell', 'getprop', 'ro.serialno')
    if ($propRes.ExitCode -eq 0) {
        $propCandidate = @($propRes.StdoutLines |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^\*\s*daemon\b' }) |
            Select-Object -Last 1
        if ($null -ne $propCandidate) {
            $hwSerial = ([string]$propCandidate).Trim()
        }
    }
    if ([string]::IsNullOrWhiteSpace($hwSerial) -or $hwSerial -ceq 'unknown') {
        $fbRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments @('get-serialno')
        if ($fbRes.ExitCode -eq 0) {
            $fbCandidate = @($fbRes.StdoutLines |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^\*\s*daemon\b' }) |
                Select-Object -Last 1
            if ($null -ne $fbCandidate) {
                $hwSerial = ([string]$fbCandidate).Trim()
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($hwSerial) -or
        $hwSerial -cmatch '\A(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}:\d{1,5}\z' -or
        $hwSerial.Contains('._adb-tls-connect._tcp', [StringComparison]::OrdinalIgnoreCase)) {
        $hwSerial = 'unknown'
    }

    $modelClean = if ([string]::IsNullOrWhiteSpace($DeviceModel)) { '' } else { $DeviceModel.Trim() }
    $logicalId = if ($hwSerial -ceq 'unknown') {
        if ($modelClean) { "unknown ($modelClean; transport=$transportType)" } else { "unknown (transport=$transportType)" }
    }
    elseif ($modelClean) {
        "$hwSerial ($modelClean; transport=$transportType)"
    }
    else {
        "$hwSerial (transport=$transportType)"
    }

    return [pscustomobject]@{
        HardwareSerial  = $hwSerial
        TransportType   = $transportType
        DeviceModel     = $modelClean
        LogicalDeviceId = $logicalId
    }
}

function Get-GatewayConfigProblem {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ConfigPath)

    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return 'gateway MCP 私密配置不存在。请从 example 复制后填写手机生成的 token。'
    }

    try {
        $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 -ErrorAction Stop |
            ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        return 'gateway MCP 私密配置不是有效 JSON。'
    }

    $gateway = $config.mcpServers.gateway
    if ($null -eq $gateway) {
        return 'gateway MCP 私密配置缺少 mcpServers.gateway。'
    }
    if ([string]$gateway.type -cne 'http') {
        return 'gateway MCP 私密配置的 type 必须为 http。'
    }
    if ([string]$gateway.url -cne 'http://127.0.0.1:8848/mcp') {
        return 'gateway MCP 私密配置的 URL 必须为本机 127.0.0.1:8848/mcp。'
    }

    $authorization = [string]$gateway.headers.Authorization
    if ([string]::IsNullOrWhiteSpace($authorization) -or
        $authorization -notmatch '(?i)^Bearer\s+([^\s]+)$') {
        return 'gateway MCP 私密配置缺少有效的 Bearer token。'
    }
    $token = $Matches[1]
    if ([string]::IsNullOrWhiteSpace($token) -or $token -ieq '<GATEWAY_TOKEN>') {
        return 'gateway MCP 私密配置仍是 token 占位符。'
    }

    return $null
}

function Get-GatewayConfigToken {
    param([Parameter(Mandatory)][string]$ConfigPath)

    if (Get-GatewayConfigProblem -ConfigPath $ConfigPath) { return $null }
    try {
        $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 -ErrorAction Stop |
            ConvertFrom-Json -ErrorAction Stop
        $authorization = [string]$config.mcpServers.gateway.headers.Authorization
        if ($authorization -match '(?i)^Bearer\s+([^\s]+)$') { return $Matches[1] }
    }
    catch {}
    return $null
}

function Set-GatewayConfigTokenFile {
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$Token
    )

    if ([string]::IsNullOrWhiteSpace($Token) -or $Token -notmatch '^[A-Za-z0-9._-]{8,256}$') {
        return $false
    }
    $directory = Split-Path -Parent $ConfigPath
    if (-not [string]::IsNullOrWhiteSpace($directory)) {
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
    }
    $temporary = Join-Path $directory ('.gateway-mcp.' + [guid]::NewGuid().ToString('N') + '.tmp')
    $payload = [ordered]@{
        mcpServers = [ordered]@{
            gateway = [ordered]@{
                type = 'http'
                url = 'http://127.0.0.1:8848/mcp'
                timeout = 420000
                headers = [ordered]@{ Authorization = "Bearer $Token" }
            }
        }
    } | ConvertTo-Json -Depth 5
    try {
        Set-Content -LiteralPath $temporary -Value $payload -Encoding utf8 -ErrorAction Stop
        Move-Item -LiteralPath $temporary -Destination $ConfigPath -Force -ErrorAction Stop
        return $true
    }
    catch { return $false }
    finally {
        $payload = $null
        if (Test-Path -LiteralPath $temporary) {
            Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
        }
    }
}

function Read-GatewayDeviceTokenViaRunAs {
    param(
        [Parameter(Mandatory)][string]$AdbCommand,
        [AllowEmptyString()][string]$Serial = ''
    )

    $res = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial `
        -Arguments @('exec-out', 'run-as', 'dev.magina.gateway', 'cat', 'shared_prefs/gateway.xml')
    if ($res.ExitCode -ne 0 -or $res.StdoutLines.Count -eq 0) { return $null }
    $text = $res.Stdout
    try {
        $match = [regex]::Match($text, '<string\s+name=["'']token["'']\s*>([^<\s]+)</string>')
        if (-not $match.Success) { return $null }
        $candidate = [string]$match.Groups[1].Value
        if ($candidate -notmatch '^[A-Za-z0-9._-]{8,256}$') { return $null }
        return $candidate
    }
    finally { $text = $null }
}

function Get-GatewayForegroundServiceState {
    param(
        [Parameter(Mandatory)][string]$AdbCommand,
        [AllowEmptyString()][string]$Serial = ''
    )

    $res = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial `
        -Arguments @('shell', 'dumpsys', 'activity', 'services', 'dev.magina.gateway/.GatewayService')
    if ($res.ExitCode -ne 0) { return 'unknown' }
    $text = $res.Combined
    if ($text -match 'ServiceRecord\{[^\r\n]*dev\.magina\.gateway/\.GatewayService(?:\s+[^\r\n}]*)?\}' -and
        $text -match '(?i)\b(?:isForeground|foreground)\s*[=:]\s*true\b') {
        return 'foreground'
    }
    if ($text -notmatch 'ServiceRecord\{' -and $text -match '(?m)^\s*\(nothing\)\s*$') { return 'absent' }
    return 'unknown'
}

function New-GatewayLocalHttpClient {
    param([int]$TimeoutSec = 3)

    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
    return $client
}

function Wait-GatewayHealthEndpoint {
    param(
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutSec = 5
    )

    $client = New-GatewayLocalHttpClient -TimeoutSec 2
    try {
        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
        while ($true) {
            $response = $null
            try {
                $response = $client.GetAsync("http://127.0.0.1:$Port/health").GetAwaiter().GetResult()
                if ($response.IsSuccessStatusCode) {
                    $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult().Trim()
                    if ($body -ceq 'ok') { return $true }
                }
            }
            catch {}
            finally {
                if ($null -ne $response) { $response.Dispose() }
            }
            if ([DateTime]::UtcNow -ge $deadline) { return $false }
            Start-Sleep -Milliseconds 250
        }
    }
    finally { $client.Dispose() }
}

function Invoke-GatewayDeviceInfoCall {
    param(
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][string]$Token
    )

    $client = New-GatewayLocalHttpClient -TimeoutSec 5
    $request = $null
    $response = $null
    try {
        $request = [Net.Http.HttpRequestMessage]::new(
            [Net.Http.HttpMethod]::Post,
            "http://127.0.0.1:$Port/mcp"
        )
        $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $Token)
        [void]$request.Headers.TryAddWithoutValidation('MCP-Protocol-Version', '2025-03-26')
        $body = '{"jsonrpc":"2.0","id":"dispatch-preflight","method":"tools/call","params":{"name":"device_info","arguments":{}}}'
        $request.Content = [Net.Http.StringContent]::new($body, [Text.Encoding]::UTF8, 'application/json')

        $response = $client.Send($request)
        $statusCode = [int]$response.StatusCode
        if ($statusCode -eq 401) {
            return [pscustomobject]@{ Ok = $false; Unauthorized = $true; Problem = 'gateway Bearer token 鉴权失败（HTTP 401）。'; Caps = @(); Model = '' }
        }
        if (-not $response.IsSuccessStatusCode) {
            return [pscustomobject]@{ Ok = $false; Unauthorized = $false; Problem = "gateway MCP /mcp 返回 HTTP $statusCode。"; Caps = @(); Model = '' }
        }
        $raw = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $rpc = ConvertFrom-Json -InputObject $raw -Depth 20 -ErrorAction Stop
        $content = @($rpc.result.content)
        if ($content.Count -lt 1 -or [string]::IsNullOrWhiteSpace([string]$content[0].text)) {
            return [pscustomobject]@{ Ok = $false; Unauthorized = $false; Problem = 'gateway device_info 响应缺少结构化正文。'; Caps = @(); Model = '' }
        }
        $envelope = ConvertFrom-Json -InputObject ([string]$content[0].text) -Depth 20 -ErrorAction Stop
        if ($envelope.ok -ne $true) {
            return [pscustomobject]@{ Ok = $false; Unauthorized = $false; Problem = 'gateway device_info 返回 ok=false。'; Caps = @(); Model = '' }
        }
        $dataProp = $envelope.PSObject.Properties['data']
        $dataObj = if ($null -ne $dataProp) { $dataProp.Value } else { $null }
        $caps = @()
        $model = ''
        if ($null -ne $dataObj) {
            $capsProp = $dataObj.PSObject.Properties['caps']
            if ($null -ne $capsProp -and $null -ne $capsProp.Value) {
                $caps = @($capsProp.Value | ForEach-Object { [string]$_ })
            }
            $modelProp = $dataObj.PSObject.Properties['model']
            if ($null -ne $modelProp -and $null -ne $modelProp.Value) {
                $model = [string]$modelProp.Value
            }
        }
        return [pscustomobject]@{ Ok = $true; Unauthorized = $false; Problem = $null; Caps = $caps; Model = $model }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Unauthorized = $false; Problem = 'gateway MCP device_info 调用失败。'; Caps = @(); Model = '' }
    }
    finally {
        if ($null -ne $response) { $response.Dispose() }
        if ($null -ne $request) { $request.Dispose() }
        $client.Dispose()
    }
}

function ConvertFrom-AccessibilityServiceList {
    param([AllowNull()]$Raw = $null)

    if ($null -eq $Raw) {
        return [pscustomobject]@{
            Raw = $null
            Normalized = ''
            LeadingColon = $false
            Members = @()
        }
    }
    $trimmed = ([string]$Raw).Trim()
    if ($trimmed -ceq 'null' -or [string]::IsNullOrEmpty($trimmed)) {
        return [pscustomobject]@{
            Raw = ''
            Normalized = ''
            LeadingColon = $false
            Members = @()
        }
    }
    $leadingColon = $trimmed.StartsWith(':')
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $members = [Collections.Generic.List[string]]::new()
    foreach ($part in @($trimmed -split ':')) {
        $item = $part.Trim()
        if (-not [string]::IsNullOrWhiteSpace($item) -and $seen.Add($item)) {
            $members.Add($item)
        }
    }
    $normalized = if ($members.Count -eq 0) {
        ''
    }
    elseif ($leadingColon) {
        ':' + ($members -join ':')
    }
    else {
        $members -join ':'
    }
    return [pscustomobject]@{
        Raw = $trimmed
        Normalized = $normalized
        LeadingColon = $leadingColon
        Members = @($members.ToArray())
    }
}

function Merge-AccessibilityServiceList {
    param(
        [AllowNull()]$BaselineRaw = $null,
        [AllowEmptyCollection()][string[]]$ObservedNonGateway = @(),
        [switch]$IncludeGateway,
        [string]$GatewayFullComponent = 'dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService',
        [string]$GatewayShortComponent = 'dev.magina.gateway/.a11y.GatewayA11yService'
    )

    $baseParsed = ConvertFrom-AccessibilityServiceList -Raw $BaselineRaw
    $baseNonGateway = @($baseParsed.Members | Where-Object { $_ -cne $GatewayFullComponent -and $_ -cne $GatewayShortComponent })
    $baseHasGateway = @($baseParsed.Members | Where-Object { $_ -ceq $GatewayFullComponent -or $_ -ceq $GatewayShortComponent }).Count -gt 0

    $mergedNonGateway = [Collections.Generic.List[string]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($item in $baseNonGateway) {
        if (-not [string]::IsNullOrWhiteSpace($item) -and $seen.Add($item)) {
            $mergedNonGateway.Add($item)
        }
    }
    foreach ($item in @($ObservedNonGateway)) {
        if (-not [string]::IsNullOrWhiteSpace($item) -and
            $item -cne $GatewayFullComponent -and
            $item -cne $GatewayShortComponent -and
            $seen.Add($item)) {
            $mergedNonGateway.Add($item)
        }
    }

    if ($IncludeGateway -and $baseHasGateway -and $mergedNonGateway.Count -eq $baseNonGateway.Count) {
        $allMatch = $true
        for ($i = 0; $i -lt $baseNonGateway.Count; $i++) {
            if ($mergedNonGateway[$i] -cne $baseNonGateway[$i]) { $allMatch = $false; break }
        }
        if ($allMatch -and -not [string]::IsNullOrEmpty($baseParsed.Raw)) {
            return $baseParsed.Raw
        }
    }

    $finalMembers = [Collections.Generic.List[string]]::new()
    foreach ($item in $mergedNonGateway) { $finalMembers.Add($item) }
    if ($IncludeGateway) { $finalMembers.Add($GatewayFullComponent) }
    if ($finalMembers.Count -eq 0) { return '' }
    if ($baseParsed.LeadingColon) { return ':' + ($finalMembers -join ':') }
    return ($finalMembers -join ':')
}

function Invoke-GatewaySettingsCommand {
    param(
        [Parameter(Mandatory)][string]$AdbCommand,
        [AllowEmptyString()][string]$Serial = '',
        [switch]$UserZero,
        [Parameter(Mandatory)][string[]]$SettingsArgs
    )

    $cmdArgs = [Collections.Generic.List[string]]::new()
    $cmdArgs.Add('shell')
    $cmdArgs.Add('settings')
    if ($UserZero) {
        $cmdArgs.Add('--user')
        $cmdArgs.Add('0')
    }
    foreach ($arg in $SettingsArgs) {
        $cmdArgs.Add($arg)
    }
    $res = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments $cmdArgs.ToArray()
    return [pscustomobject]@{
        ExitCode = $res.ExitCode
        Stdout   = $res.Combined.Trim()
    }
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

    if ($null -eq $TargetServicesRaw) {
        return [pscustomobject]@{ Restored = $false; Verified = $true; Reason = 'no-baseline' }
    }
    $targetNorm = ([string]$TargetServicesRaw).Trim()
    $targetIsCleared = ($targetNorm -ceq 'null' -or [string]::IsNullOrEmpty($targetNorm))
    $targetEnabledStr = if ($null -eq $TargetEnabled) { $null } else { ([string]$TargetEnabled).Trim() }
    $validTargetEnabled = ($null -ne $targetEnabledStr -and $targetEnabledStr -cin @('0', '1'))

    if ($MaxAttempts -lt 1) { $MaxAttempts = 1 }
    $didWrite = $false

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $readSvc = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -UserZero:$UserZero `
            -SettingsArgs @('get', 'secure', 'enabled_accessibility_services')
        if ($readSvc.ExitCode -ne 0) {
            if ($attempt -lt $MaxAttempts) {
                if ($SettleDelayMs -gt 0) { Start-Sleep -Milliseconds $SettleDelayMs }
                continue
            }
            return [pscustomobject]@{ Restored = $didWrite; Verified = $false; Reason = 'read-services-failed' }
        }

        $curNorm = $readSvc.Stdout
        $curIsCleared = ($curNorm -ceq 'null' -or [string]::IsNullOrEmpty($curNorm))
        $servicesMatch = if ($targetIsCleared) { $curIsCleared } else { $curNorm -ceq $targetNorm }

        $enabledMatch = $true
        if ($validTargetEnabled) {
            $readEnabled = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -UserZero:$UserZero `
                -SettingsArgs @('get', 'secure', 'accessibility_enabled')
            $enabledMatch = ($readEnabled.ExitCode -eq 0 -and $readEnabled.Stdout -ceq $targetEnabledStr)
        }

        if ($servicesMatch -and $enabledMatch) {
            return [pscustomobject]@{
                Restored = $didWrite
                Verified = $true
                Reason = if ($didWrite) { 'restored' } else { 'already-matched' }
            }
        }

        if (-not $servicesMatch) {
            if ($targetIsCleared) {
                $writeSvc = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -UserZero:$UserZero `
                    -SettingsArgs @('delete', 'secure', 'enabled_accessibility_services')
            }
            else {
                $writeSvc = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -UserZero:$UserZero `
                    -SettingsArgs @('put', 'secure', 'enabled_accessibility_services', $targetNorm)
            }
            if ($writeSvc.ExitCode -ne 0) {
                if ($attempt -lt $MaxAttempts) {
                    if ($SettleDelayMs -gt 0) { Start-Sleep -Milliseconds $SettleDelayMs }
                    continue
                }
                return [pscustomobject]@{ Restored = $didWrite; Verified = $false; Reason = 'write-services-failed' }
            }
            $didWrite = $true
        }

        if ($validTargetEnabled -and -not $enabledMatch) {
            $writeEnabled = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -UserZero:$UserZero `
                -SettingsArgs @('put', 'secure', 'accessibility_enabled', $targetEnabledStr)
            if ($writeEnabled.ExitCode -ne 0) {
                if ($attempt -lt $MaxAttempts) {
                    if ($SettleDelayMs -gt 0) { Start-Sleep -Milliseconds $SettleDelayMs }
                    continue
                }
                return [pscustomobject]@{ Restored = $didWrite; Verified = $false; Reason = 'write-enabled-failed' }
            }
            $didWrite = $true
        }

        if ($SettleDelayMs -gt 0) {
            Start-Sleep -Milliseconds $SettleDelayMs
        }
    }

    $finalReadSvc = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -UserZero:$UserZero `
        -SettingsArgs @('get', 'secure', 'enabled_accessibility_services')
    if ($finalReadSvc.ExitCode -eq 0) {
        $finalNorm = $finalReadSvc.Stdout
        $finalIsCleared = ($finalNorm -ceq 'null' -or [string]::IsNullOrEmpty($finalNorm))
        $finalSvcMatch = if ($targetIsCleared) { $finalIsCleared } else { $finalNorm -ceq $targetNorm }
        $finalEnabledMatch = $true
        if ($validTargetEnabled) {
            $finalReadEn = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -UserZero:$UserZero `
                -SettingsArgs @('get', 'secure', 'accessibility_enabled')
            $finalEnabledMatch = ($finalReadEn.ExitCode -eq 0 -and $finalReadEn.Stdout -ceq $targetEnabledStr)
        }
        if ($finalSvcMatch -and $finalEnabledMatch) {
            return [pscustomobject]@{ Restored = $didWrite; Verified = $true; Reason = 'restored' }
        }
    }

    return [pscustomobject]@{ Restored = $didWrite; Verified = $false; Reason = 'drift-persisted' }
}

function Invoke-GatewayBoundedAccessibilityRebind {
    param(
        [Parameter(Mandatory)][string]$AdbCommand,
        [AllowEmptyString()][string]$Serial = '',
        [int]$RebindPauseMs = 300
    )

    $actRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial `
        -Arguments @('shell', 'dumpsys', 'activity', 'activities')
    $actExit = $actRes.ExitCode
    $actText = $actRes.Combined
    if ($actExit -eq 0 -and
        $actText -match '(?m)(?:topResumedActivity|mResumedActivity)\s*[:=][^\r\n]*\bcom\.android\.settings/') {
        return 'gateway_a11y_not_ready：当前前台为系统设置（com.android.settings），为避开安全中心监控不自动重绑，请先退回桌面或目标 App 后重试。'
    }
    if ($actExit -ne 0 -or
        $actText -notmatch '(?:topResumedActivity|mResumedActivity)\s*[:=]\s*ActivityRecord\{[^}\r\n]*\bu\d+\s+[\w.]+/') {
        return 'gateway_a11y_not_ready：无法确认当前前台应用，已停止预检。'
    }

    $fullComp = 'dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService'
    $shortComp = 'dev.magina.gateway/.a11y.GatewayA11yService'
    $curRead = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -SettingsArgs @('get', 'secure', 'enabled_accessibility_services')
    if ($curRead.ExitCode -ne 0) {
        return 'gateway_a11y_not_ready：无法读取 enabled_accessibility_services 进行无障碍重绑。'
    }
    $preParsed = ConvertFrom-AccessibilityServiceList -Raw $curRead.Stdout
    $preNonGateway = @($preParsed.Members | Where-Object { $_ -cne $fullComp -and $_ -cne $shortComp })

    if ($preNonGateway.Count -gt 0) {
        $withoutValue = if ($preParsed.LeadingColon) { ':' + ($preNonGateway -join ':') } else { $preNonGateway -join ':' }
        $resetRes = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial `
            -SettingsArgs @('put', 'secure', 'enabled_accessibility_services', $withoutValue)
    }
    else {
        $resetRes = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial `
            -SettingsArgs @('delete', 'secure', 'enabled_accessibility_services')
    }
    if ($resetRes.ExitCode -ne 0) {
        return 'gateway_a11y_not_ready：重置 enabled_accessibility_services 失败。'
    }
    if ($RebindPauseMs -gt 0) {
        Start-Sleep -Milliseconds $RebindPauseMs
    }

    $observedNonGateway = @()
    $postRead = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -SettingsArgs @('get', 'secure', 'enabled_accessibility_services')
    if ($postRead.ExitCode -eq 0) {
        $postParsed = ConvertFrom-AccessibilityServiceList -Raw $postRead.Stdout
        $observedNonGateway = @($postParsed.Members | Where-Object { $_ -cne $fullComp -and $_ -cne $shortComp })
    }
    $targetValue = Merge-AccessibilityServiceList -BaselineRaw $preParsed.Raw `
        -ObservedNonGateway $observedNonGateway -IncludeGateway `
        -GatewayFullComponent $fullComp -GatewayShortComponent $shortComp

    $rebindPut = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial `
        -SettingsArgs @('put', 'secure', 'enabled_accessibility_services', $targetValue)
    if ($rebindPut.ExitCode -ne 0) {
        if ([string]::IsNullOrEmpty($preParsed.Raw)) {
            [void](Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial `
                -SettingsArgs @('delete', 'secure', 'enabled_accessibility_services'))
        }
        else {
            [void](Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial `
                -SettingsArgs @('put', 'secure', 'enabled_accessibility_services', $preParsed.Raw))
        }
        return 'gateway_a11y_not_ready：重新写入 enabled_accessibility_services 失败。'
    }
    $enableRes = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial `
        -SettingsArgs @('put', 'secure', 'accessibility_enabled', '1')
    if ($enableRes.ExitCode -ne 0) {
        if ([string]::IsNullOrEmpty($preParsed.Raw)) {
            [void](Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial `
                -SettingsArgs @('delete', 'secure', 'enabled_accessibility_services'))
        }
        else {
            [void](Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial `
                -SettingsArgs @('put', 'secure', 'enabled_accessibility_services', $preParsed.Raw))
        }
        return 'gateway_a11y_not_ready：启用 accessibility_enabled 失败。'
    }
    return $null
}

function Stop-GatewayPreflightOwnedResources {
    [CmdletBinding()]
    param(
        [AllowNull()]$State,
        [string]$AdbCommand = 'adb',
        [int]$A11yRestoreSettleMs = -1,
        [int]$A11yRestoreMaxAttempts = -1
    )

    if ($null -eq $State) { return }
    $serialProp = $State.PSObject.Properties['Serial']
    $stateSerial = if ($null -ne $serialProp -and -not [string]::IsNullOrWhiteSpace([string]$serialProp.Value)) {
        [string]$serialProp.Value
    } else { '' }

    if ($State.StartedService) {
        $stopRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $stateSerial `
            -Arguments @('shell', 'am', 'stopservice', '-n', 'dev.magina.gateway/.GatewayService')
        # Android 16 上 am stopservice 会把 Service stopped 打到 stderr 并返回 255，属正常停止。
        if ($stopRes.ExitCode -ne 0 -and $stopRes.Combined -notmatch '(?i)Service stopped') {
            $service = Get-GatewayForegroundServiceState -AdbCommand $AdbCommand -Serial $stateSerial
            if ($service -eq 'foreground') {
                # PA2553 上 shell 无法停止非导出服务。租约仍在，只撤销预检自己的启动。
                $runAsStopRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $stateSerial `
                    -Arguments @('shell', 'run-as', 'dev.magina.gateway', 'am', 'stopservice', '--user', '0', '-n', 'dev.magina.gateway/.GatewayService')
                if ($runAsStopRes.ExitCode -ne 0 -and $runAsStopRes.Combined -notmatch '(?i)Service stopped') {
                    Write-Warning '所属应用身份停止本轮 GatewayService 失败。'
                }
            }
            elseif ($service -ne 'absent') { Write-Warning '无法核实本轮 GatewayService 的停止状态。' }
        }
        $State.StartedService = $false
    }
    if ($State.PortForwarded -eq $true) {
        [void](Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $stateSerial `
            -Arguments @('forward', '--remove', "tcp:$($State.Port)"))
        $State.PortForwarded = $false
    }

    $skipProp = $State.PSObject.Properties['SkipAccessibilityBaselineRestore']
    $skipRestore = ($null -ne $skipProp -and [bool]$skipProp.Value)
    $origSvcProp = $State.PSObject.Properties['OriginalAccessibilityServices']
    $origSvc = if ($null -ne $origSvcProp) { $origSvcProp.Value } else { $null }
    if (-not $skipRestore -and $null -ne $origSvc) {
        $origEnProp = $State.PSObject.Properties['OriginalAccessibilityEnabled']
        $origEn = if ($null -ne $origEnProp) { $origEnProp.Value } else { $null }
        $settleProp = $State.PSObject.Properties['AccessibilityRestoreSettleMs']
        $settleMs = if ($A11yRestoreSettleMs -ge 0) { $A11yRestoreSettleMs }
            elseif ($null -ne $settleProp -and $null -ne $settleProp.Value) { [int]$settleProp.Value }
            else { 500 }
        $attemptsProp = $State.PSObject.Properties['AccessibilityRestoreMaxAttempts']
        $maxAttempts = if ($A11yRestoreMaxAttempts -ge 1) { $A11yRestoreMaxAttempts }
            elseif ($null -ne $attemptsProp -and $null -ne $attemptsProp.Value) { [int]$attemptsProp.Value }
            else { 3 }
        try {
            $restoreRes = Restore-AccessibilityServicesBaseline -AdbCommand $AdbCommand -Serial $stateSerial `
                -TargetServicesRaw $origSvc -TargetEnabled $origEn `
                -SettleDelayMs $settleMs -MaxAttempts $maxAttempts
            if (-not $restoreRes.Verified) {
                Write-Warning "收尾未能还原 enabled_accessibility_services 基线（$($restoreRes.Reason)）。"
            }
        }
        catch {
            Write-Warning "收尾还原 enabled_accessibility_services 基线异常：$($_.Exception.Message)"
        }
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

    if ($PSBoundParameters.ContainsKey('Serial') -and -not $PSBoundParameters.ContainsKey('HasExplicitSerial')) {
        $HasExplicitSerial = $true
    }
    if ($HasExplicitSerial -or -not [string]::IsNullOrEmpty($Serial)) {
        $Serial = Assert-GatewayValidSerial -Serial $Serial
    }

    $effectivePort = if ($Port -eq 0) { [int](Get-GatewayPreflightPort) } else { $Port }
    if ($effectivePort -lt 1024 -or $effectivePort -gt 65535) {
        throw "本地转发端口（-Port）必须在 1024..65535 范围内（实际：$effectivePort）。"
    }
    $effectiveRemotePort = if ($RemotePort -eq 0) { [int](Get-GatewayDevicePort) } else { $RemotePort }
    if ($effectiveRemotePort -lt 1024 -or $effectiveRemotePort -gt 65535) {
        throw "设备侧网关端口（-RemotePort）必须在 1024..65535 范围内（实际：$effectiveRemotePort）。"
    }

    Assert-GatewayLocalAdbServer

    $state = [pscustomobject]@{
        Problem                          = $null
        StartedService                   = $false
        PortForwarded                    = $false
        Port                             = $effectivePort
        RemotePort                       = $effectiveRemotePort
        Serial                           = ''
        TransportType                    = 'default'
        HardwareSerial                   = ''
        DeviceModel                      = ''
        LogicalDeviceId                  = ''
        OriginalAccessibilityServices    = $null
        OriginalAccessibilityEnabled     = $null
        SkipAccessibilityBaselineRestore = [bool]$SkipAccessibilityRebind
        AccessibilityRestoreSettleMs     = $A11yRestoreSettleMs
        AccessibilityRestoreMaxAttempts  = $A11yRestoreMaxAttempts
    }

    $target = Resolve-GatewayAdbDeviceTarget -AdbCommand $AdbCommand -Serial $Serial -HasExplicitSerial:$HasExplicitSerial
    if (-not $target.Ok) {
        $state.Problem = $target.Message
        return $state
    }
    $resolvedSerial = $target.Serial
    $state.Serial = $resolvedSerial
    $state.TransportType = Get-GatewayTransportType -Serial $resolvedSerial

    $wakeRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolvedSerial `
        -Arguments @('shell', 'input', 'keyevent', 'KEYCODE_WAKEUP')
    if ($wakeRes.ExitCode -ne 0) {
        $state.Problem = '设备唤醒失败（adb shell input keyevent）。'
        return $state
    }

    if (-not $SkipAccessibilityRebind) {
        try {
            $a11ySvcRead = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $resolvedSerial `
                -SettingsArgs @('get', 'secure', 'enabled_accessibility_services')
            if ($a11ySvcRead.ExitCode -eq 0 -and $a11ySvcRead.Stdout -notmatch '[\r\n]') {
                $state.OriginalAccessibilityServices = $a11ySvcRead.Stdout
                $a11yEnRead = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $resolvedSerial `
                    -SettingsArgs @('get', 'secure', 'accessibility_enabled')
                if ($a11yEnRead.ExitCode -eq 0 -and $a11yEnRead.Stdout -in @('0', '1')) {
                    $state.OriginalAccessibilityEnabled = $a11yEnRead.Stdout
                }
            }
        }
        catch {}
    }

    $serviceState = Get-GatewayForegroundServiceState -AdbCommand $AdbCommand -Serial $resolvedSerial
    if ($serviceState -eq 'unknown') {
        $state.Problem = '无法确认 GatewayService 正在前台运行或尚未启动，已停止预检。'
        return $state
    }
    if ($serviceState -eq 'absent') {
        $startRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolvedSerial `
            -Arguments @('shell', 'am', 'start-foreground-service', '-n', 'dev.magina.gateway/.GatewayService')
        $startExit = $startRes.ExitCode
        if ($startExit -ne 0) {
            $runAsStartRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolvedSerial `
                -Arguments @('shell', 'run-as', 'dev.magina.gateway', 'am', 'start-foreground-service', '--user', '0', '-n', 'dev.magina.gateway/.GatewayService')
            $startExit = $runAsStartRes.ExitCode
        }
        if ($startExit -ne 0) {
            $state.Problem = 'gateway 前台服务未运行且自动拉起失败。若设备处于冷态无进程，请先显式运行 scripts/bootstrap-gateway.ps1。'
            return $state
        }
        $state.StartedService = $true
        $deadline = [DateTime]::UtcNow.AddSeconds(3)
        $running = $false
        while ($true) {
            if ((Get-GatewayForegroundServiceState -AdbCommand $AdbCommand -Serial $resolvedSerial) -eq 'foreground') { $running = $true; break }
            if ([DateTime]::UtcNow -ge $deadline) { break }
            Start-Sleep -Milliseconds 250
        }
        if (-not $running) {
            $state.Problem = 'gateway 前台服务启动后未进入前台运行状态。'
            Stop-GatewayPreflightOwnedResources -State $state -AdbCommand $AdbCommand
            return $state
        }
    }

    $localEndpoint = "tcp:$effectivePort"
    $remoteEndpoint = "tcp:$effectiveRemotePort"
    $fwdRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolvedSerial `
        -Arguments @('forward', '--no-rebind', $localEndpoint, $remoteEndpoint)
    if ($fwdRes.ExitCode -eq 0) {
        $state.PortForwarded = $true
    }
    else {
        # ADB 的转发列表跨设备；只有当前设备的同一本地->远端映射可以借用，使用序数精确匹配。
        $listRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolvedSerial `
            -Arguments @('forward', '--list')
        $listed = @($listRes.StdoutLines |
            ForEach-Object { $_.Trim() -replace '\s+', ' ' } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $expectedMapping = "$resolvedSerial $localEndpoint $remoteEndpoint"
        $hasExactMapping = [System.Linq.Enumerable]::Contains([string[]]$listed, $expectedMapping, [StringComparer]::Ordinal)
        if ($listRes.ExitCode -ne 0 -or -not $hasExactMapping) {
            $state.Problem = "gateway 端口转发失败，未确认 $localEndpoint -> $remoteEndpoint 属于当前设备的同一映射。"
            Stop-GatewayPreflightOwnedResources -State $state -AdbCommand $AdbCommand
            return $state
        }
    }

    $configProblem = Get-GatewayConfigProblem -ConfigPath $ConfigPath
    if ($configProblem -and ($configProblem -like '*不存在*' -or $configProblem -like '*占位符*')) {
        $deviceToken = Read-GatewayDeviceTokenViaRunAs -AdbCommand $AdbCommand -Serial $resolvedSerial
        try {
            if ($deviceToken) {
                [void](Set-GatewayConfigTokenFile -ConfigPath $ConfigPath -Token $deviceToken)
            }
        }
        finally { $deviceToken = $null }
        $configProblem = Get-GatewayConfigProblem -ConfigPath $ConfigPath
    }
    if ($configProblem) {
        $state.Problem = $configProblem
        Stop-GatewayPreflightOwnedResources -State $state -AdbCommand $AdbCommand
        return $state
    }

    if (-not (Wait-GatewayHealthEndpoint -Port $effectivePort -TimeoutSec $HealthTimeoutSec)) {
        $state.Problem = "gateway 本地 /health 探测超时（127.0.0.1:$effectivePort）。"
        Stop-GatewayPreflightOwnedResources -State $state -AdbCommand $AdbCommand
        return $state
    }

    $token = Get-GatewayConfigToken -ConfigPath $ConfigPath
    try {
        $probe = Invoke-GatewayDeviceInfoCall -Port $effectivePort -Token $token
        if ($probe.Unauthorized) {
            $deviceToken = Read-GatewayDeviceTokenViaRunAs -AdbCommand $AdbCommand -Serial $resolvedSerial
            try {
                if ($deviceToken -and $deviceToken -cne $token -and
                    (Set-GatewayConfigTokenFile -ConfigPath $ConfigPath -Token $deviceToken)) {
                    $token = $deviceToken
                    $probe = Invoke-GatewayDeviceInfoCall -Port $effectivePort -Token $token
                }
            }
            finally { $deviceToken = $null }
        }
        if (-not $probe.Ok) {
            $state.Problem = $probe.Problem
            Stop-GatewayPreflightOwnedResources -State $state -AdbCommand $AdbCommand
            return $state
        }
        $deviceModel = if ($null -ne $probe.PSObject.Properties['Model']) { [string]$probe.Model } else { '' }
        if ('a11y' -in $probe.Caps) {
            $identity = Get-GatewayLogicalDeviceIdentity -AdbCommand $AdbCommand -Serial $resolvedSerial -DeviceModel $deviceModel
            $state.TransportType = $identity.TransportType
            $state.HardwareSerial = $identity.HardwareSerial
            $state.DeviceModel = $identity.DeviceModel
            $state.LogicalDeviceId = $identity.LogicalDeviceId
            return $state
        }
        if ($SkipAccessibilityRebind) {
            $state.Problem = 'gateway_a11y_not_ready：准备任务未获准修改无障碍设置。'
            Stop-GatewayPreflightOwnedResources -State $state -AdbCommand $AdbCommand
            return $state
        }

        $rebindError = Invoke-GatewayBoundedAccessibilityRebind -AdbCommand $AdbCommand -Serial $resolvedSerial
        if ($rebindError) {
            $state.Problem = $rebindError
            Stop-GatewayPreflightOwnedResources -State $state -AdbCommand $AdbCommand
            return $state
        }

        $rebindDeadline = [DateTime]::UtcNow.AddSeconds($A11yRebindTimeoutSec)
        while ($true) {
            Start-Sleep -Milliseconds 400
            $recheck = Invoke-GatewayDeviceInfoCall -Port $effectivePort -Token $token
            if ($recheck.Ok -and 'a11y' -in $recheck.Caps) {
                $recheckModel = if ($null -ne $recheck.PSObject.Properties['Model'] -and -not [string]::IsNullOrWhiteSpace([string]$recheck.Model)) {
                    [string]$recheck.Model
                } else { $deviceModel }
                $identity = Get-GatewayLogicalDeviceIdentity -AdbCommand $AdbCommand -Serial $resolvedSerial -DeviceModel $recheckModel
                $state.TransportType = $identity.TransportType
                $state.HardwareSerial = $identity.HardwareSerial
                $state.DeviceModel = $identity.DeviceModel
                $state.LogicalDeviceId = $identity.LogicalDeviceId
                return $state
            }
            if ([DateTime]::UtcNow -ge $rebindDeadline) { break }
        }
        $state.Problem = 'gateway_a11y_not_ready：单次无障碍重绑后 a11y 仍未就绪，请人工在系统无障碍设置中重开网关服务。'
        Stop-GatewayPreflightOwnedResources -State $state -AdbCommand $AdbCommand
        return $state
    }
    finally { $token = $null }
}
