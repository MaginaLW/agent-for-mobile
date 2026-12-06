#Requires -Version 7

# 不声明 Set-StrictMode（遵循 dot-source 约定），内部兼容 StrictMode 3.0。

function Get-GatewayBoundAccessibilitySection {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$DumpsysText)
    $lines = @($DumpsysText -split "`r?`n")
    $sections = [Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch '(?i)^(?<indent>\s*)(?:m)?bound\s*services?\s*[:=](?<inline>.*)$') { continue }
        $headerIndent = $Matches['indent'].Length
        $sec = [Collections.Generic.List[string]]::new()
        if (-not [string]::IsNullOrWhiteSpace([string]$Matches['inline'])) { $sec.Add(([string]$Matches['inline']).Trim()) }
        for ($j = $i + 1; $j -lt $lines.Count; $j++) {
            $cand = $lines[$j]
            if ([string]::IsNullOrWhiteSpace($cand)) { if ($sec.Count -gt 0) { break }; continue }
            if (($cand.Length - $cand.TrimStart().Length) -le $headerIndent) { break }
            $sec.Add($cand.Trim())
        }
        $sections.Add(($sec -join "`n"))
    }
    return @($sections)
}

function Test-GatewayAccessibilityComponentBound {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$DumpsysText,
        [Parameter(Mandatory)][string]$Component,
        [string]$Label = ''
    )
    $sep = $Component.IndexOf('/')
    if ($sep -lt 1) { return $false }
    $pkg = $Component.Substring(0, $sep); $cls = $Component.Substring($sep + 1)
    $short = if ($cls.StartsWith("$pkg.", [StringComparison]::Ordinal)) { "$pkg/.$($cls.Substring($pkg.Length + 1))" } else { $Component }
    foreach ($sec in @(Get-GatewayBoundAccessibilitySection -DumpsysText $DumpsysText)) {
        if ($sec.Contains($Component, [StringComparison]::Ordinal) -or $sec.Contains($short, [StringComparison]::Ordinal)) { return $true }
        if (-not [string]::IsNullOrEmpty($Label) -and
            ($sec.Contains("label=$Label,", [StringComparison]::Ordinal) -or $sec.Contains("label=$Label]", [StringComparison]::Ordinal))) { return $true }
    }
    return $false
}

function ConvertTo-ForensicsRedactedEndpoint {
    param([AllowNull()][AllowEmptyString()][string]$Text = '')
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    return [regex]::Replace($Text, '(?<![0-9.])(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}:\d{1,5}(?!\d)', '<wireless-endpoint>')
}

function Get-GatewayTransportHealthSnapshot {
    [CmdletBinding()]
    param(
        [string]$AdbCommand = 'adb',
        [AllowEmptyString()][string]$Serial = '',
        [AllowEmptyString()][string]$TransportType = '',
        [AllowEmptyString()][string]$HardwareSerial = '',
        [int]$Port = 0,
        [ValidateRange(1, 30)][int]$HealthTimeoutSec = 2,
        [AllowNull()]$PreflightState = $null,
        [string]$Slug = '',
        [int]$Leg = 1,
        [string]$Executor = 'gateway',
        [string]$Brain = 'codex',
        [string]$TraceFile = '',
        [bool]$LandscapePrepare = $false
    )
    if ($Port -le 0) { $Port = if (Get-Command Get-GatewayPreflightPort -ErrorAction SilentlyContinue) { [int](Get-GatewayPreflightPort) } else { 8848 } }
    $fullComp = 'dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService'
    $shortComp = 'dev.magina.gateway/.a11y.GatewayA11yService'
    $getProp = { param($o,$n) if ($null -ne $o -and $null -ne $o.PSObject.Properties[$n]) { $o.PSObject.Properties[$n].Value } else { $null } }
    $preflightStarted = if ($null -ne (& $getProp $PreflightState 'StartedService')) { [bool](& $getProp $PreflightState 'StartedService') } else { $null }
    $preflightForwarded = if ($null -ne (& $getProp $PreflightState 'PortForwarded')) { [bool](& $getProp $PreflightState 'PortForwarded') } else { $null }
    if ([string]::IsNullOrWhiteSpace($Serial) -and (& $getProp $PreflightState 'Serial')) { $Serial = [string](& $getProp $PreflightState 'Serial') }
    if ([string]::IsNullOrWhiteSpace($TransportType) -and (& $getProp $PreflightState 'TransportType')) { $TransportType = [string](& $getProp $PreflightState 'TransportType') }
    if ([string]::IsNullOrWhiteSpace($HardwareSerial) -and (& $getProp $PreflightState 'HardwareSerial')) { $HardwareSerial = [string](& $getProp $PreflightState 'HardwareSerial') }

    $adbPrefix = @()
    if (-not [string]::IsNullOrWhiteSpace($Serial)) {
        if (Get-Command Assert-GatewayValidSerial -ErrorAction SilentlyContinue) { $Serial = Assert-GatewayValidSerial -Serial $Serial }
        elseif ($Serial -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z' -or $Serial.Contains('..', [StringComparison]::Ordinal)) { throw '设备序列号（-Serial）格式非法。' }
        $adbPrefix = @('-s', $Serial)
    }
    if ([string]::IsNullOrWhiteSpace($TransportType)) {
        $TransportType = if (Get-Command Get-GatewayTransportType -ErrorAction SilentlyContinue) { Get-GatewayTransportType -Serial $Serial }
            elseif ([string]::IsNullOrWhiteSpace($Serial)) { 'default' }
            elseif ($Serial -cmatch '\A(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}:\d{1,5}\z' -or $Serial.Contains('._adb-tls-connect._tcp', [StringComparison]::OrdinalIgnoreCase)) { 'wireless' }
            else { 'usb' }
    }
    $runAdb = {
        param([string[]]$a)
        $global:LASTEXITCODE = 0
        $out = @(& $AdbCommand @adbPrefix @a 2>&1 | ForEach-Object { "$_" })
        return @{ Exit = $LASTEXITCODE; Lines = $out }
    }
    $joinErr = { param($lines,$fallback) $e = ConvertTo-ForensicsRedactedEndpoint -Text ((@($lines | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ' ')); if ($e) { $e } else { $fallback } }

    # 1. adb_forward
    $adbForward = [ordered]@{ probe_ok=$false; exit_code=$null; total_count=0; port_mappings=@(); port_mapped=$null; error=$null }
    try {
        $r = & $runAdb @('forward','--list'); $adbForward.exit_code = $r.Exit
        if ($r.Exit -eq 0) {
            $fl = @($r.Lines | ForEach-Object { $_.Trim() -replace '\s+', ' ' } | Where-Object { $_ })
            $pm = @($fl | Where-Object { $_ -match "(?:^|\s)tcp:$Port(?:\s|$)" } | ForEach-Object { ConvertTo-ForensicsRedactedEndpoint -Text $_ })
            $adbForward.probe_ok = $true; $adbForward.total_count = $fl.Count; $adbForward.port_mappings = @($pm); $adbForward.port_mapped = ($pm.Count -gt 0)
        } else { $adbForward.error = & $joinErr $r.Lines "adb forward --list exited with $($r.Exit)" }
    } catch { $adbForward.error = ConvertTo-ForensicsRedactedEndpoint -Text $_.Exception.Message }

    # 2. /health（不带 Authorization）
    $healthUrl = "http://127.0.0.1:$Port/health"
    $health = [ordered]@{ url=$healthUrl; reachable=$false; http_status=$null; body_ok=$false; error_type=$null; error=$null }
    $client = $null; $resp = $null
    try {
        if (Get-Command New-GatewayLocalHttpClient -ErrorAction SilentlyContinue) { $client = New-GatewayLocalHttpClient -TimeoutSec $HealthTimeoutSec }
        else { $h = [Net.Http.HttpClientHandler]::new(); $h.UseProxy = $false; $h.AllowAutoRedirect = $false; $client = [Net.Http.HttpClient]::new($h); $client.Timeout = [TimeSpan]::FromSeconds($HealthTimeoutSec) }
        $resp = $client.GetAsync($healthUrl).GetAwaiter().GetResult()
        $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $health.reachable = $true; $health.http_status = [int]$resp.StatusCode; $health.body_ok = ($resp.IsSuccessStatusCode -and ([string]$body).Trim() -ceq 'ok')
    } catch { $health.error_type = $_.Exception.GetType().FullName; $health.error = $_.Exception.Message }
    finally { if ($null -ne $resp) { $resp.Dispose() }; if ($null -ne $client) { $client.Dispose() } }

    # 3. gateway_service
    $gatewayService = [ordered]@{ probe_ok=$false; state='unknown'; preflight_started_service=$preflightStarted; preflight_port_forwarded=$preflightForwarded; error=$null }
    try {
        $svc = if (-not [string]::IsNullOrWhiteSpace($Serial)) { Get-GatewayForegroundServiceState -AdbCommand $AdbCommand -Serial $Serial } else { Get-GatewayForegroundServiceState -AdbCommand $AdbCommand }
        $gatewayService.state = $svc; $gatewayService.probe_ok = ($svc -in @('foreground','absent'))
        if ($svc -eq 'unknown') { $gatewayService.error = 'dumpsys activity services returned unknown' }
    } catch { $gatewayService.error = ConvertTo-ForensicsRedactedEndpoint -Text $_.Exception.Message }

    # 4. accessibility
    $accessibility = [ordered]@{
        enabled_query_ok=$false; enabled_exit_code=$null; gateway_enabled=$null; enabled_count=$null; enabled_services=@(); enabled_error=$null
        dumpsys_ok=$false; dumpsys_exit_code=$null; gateway_bound=$null; bound_section_count=0; bound_sections=@(); dumpsys_error=$null
    }
    try {
        $r = & $runAdb @('shell','settings','get','secure','enabled_accessibility_services'); $accessibility.enabled_exit_code = $r.Exit
        if ($r.Exit -eq 0) {
            $rawEn = ($r.Lines -join "`n").Trim(); if ($rawEn -ceq 'null') { $rawEn = '' }
            $list = @($rawEn -split ':' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            $accessibility.enabled_query_ok = $true; $accessibility.gateway_enabled = (@($list | Where-Object { $_ -ceq $fullComp -or $_ -ceq $shortComp }).Count -gt 0)
            $accessibility.enabled_count = $list.Count; $accessibility.enabled_services = @($list)
        } else { $accessibility.enabled_error = & $joinErr $r.Lines "settings get secure enabled_accessibility_services exited with $($r.Exit)" }
    } catch { $accessibility.enabled_error = ConvertTo-ForensicsRedactedEndpoint -Text $_.Exception.Message }
    try {
        $r = & $runAdb @('shell','dumpsys','accessibility'); $accessibility.dumpsys_exit_code = $r.Exit
        if ($r.Exit -eq 0) {
            $txt = $r.Lines -join "`n"
            $secs = @(Get-GatewayBoundAccessibilitySection -DumpsysText $txt)
            $bounded = @(for ($i = 0; $i -lt [Math]::Min($secs.Count, 16); $i++) {
                $s = [string]$secs[$i]; if ($s.Length -gt 512) { $s.Substring(0, 512) + '...(truncated)' } else { $s }
            })
            $accessibility.dumpsys_ok = $true
            $accessibility.gateway_bound = [bool](Test-GatewayAccessibilityComponentBound -DumpsysText $txt -Component $fullComp -Label '执行网关')
            $accessibility.bound_section_count = $secs.Count; $accessibility.bound_sections = @($bounded)
        } else { $accessibility.dumpsys_error = & $joinErr $r.Lines "dumpsys accessibility exited with $($r.Exit)" }
    } catch { $accessibility.dumpsys_error = ConvertTo-ForensicsRedactedEndpoint -Text $_.Exception.Message }

    return [ordered]@{
        schema='dispatch-transport-health-snapshot/v1'; captured_at_utc=[DateTime]::UtcNow.ToString('o')
        slug=$Slug; leg=$Leg; executor=$Executor; brain=$Brain; trace_file=$TraceFile; port=$Port
        transport_type=$TransportType; hardware_serial=(ConvertTo-ForensicsRedactedEndpoint -Text $HardwareSerial)
        landscape_prepare=$LandscapePrepare; adb_forward=$adbForward; health=$health; gateway_service=$gatewayService; accessibility=$accessibility
    }
}
