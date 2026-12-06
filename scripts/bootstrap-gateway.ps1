#Requires -Version 7.5
<#
PA2553 / Android 16 显式冷态起服助手（MainActivity + run-as start-foreground-service + 只读无障碍检查）。
#>
[CmdletBinding()]
param(
    [string]$AdbCommand = 'adb',
    [string]$Serial = '',
    [ValidateRange(1, 30)][int]$TimeoutSec = 8,
    [ValidateRange(0, 5000)][int]$SettleDelayMs = 500,
    [switch]$ReturnHome,
    [switch]$SkipA11yCheck,
    [switch]$Json
)

$SerialWasExplicit = $PSBoundParameters.ContainsKey('Serial')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

. (Join-Path $PSScriptRoot 'lib\dispatch-profile.ps1')
. (Join-Path $PSScriptRoot 'lib\dispatch-forensics.ps1')
if ($SerialWasExplicit) { $Serial = Assert-GatewayValidSerial -Serial $Serial }

function Read-GatewayAccessibilityStatusReadOnly {
    param([Parameter(Mandatory)][string]$AdbCommand, [AllowEmptyString()][string]$Serial = '')
    $full = $script:GatewayFullA11yComponent; $short = $script:GatewayShortA11yComponent
    $enabledRaw = $null; $enabledOk = $false; $gwEnabled = $false; $leading = $false
    $svcRead = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -SettingsArgs @('get','secure','enabled_accessibility_services')
    if ($svcRead.ExitCode -eq 0) {
        $enabledOk = $true; $p = ConvertFrom-AccessibilityServiceList -Raw $svcRead.Stdout
        $enabledRaw = $p.Raw; $leading = $p.LeadingColon
        $gwEnabled = (@($p.Members | Where-Object { $_ -ceq $full -or $_ -ceq $short }).Count -gt 0)
    }
    $dumpsysOk = $false; $gwBound = $false; $gwCrashed = $false
    $dumpRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments @('shell','dumpsys','accessibility')
    if ($dumpRes.ExitCode -eq 0) {
        $dumpsysOk = $true
        $gwBound = Test-GatewayAccessibilityComponentBound -DumpsysText $dumpRes.Combined -Component $full -Label '执行网关'
        if ($dumpRes.Combined -match '(?is)Crashed\s+services\s*[:=]\s*\{([^}]*)\}') {
            $gwCrashed = ([string]$Matches[1]).Contains('dev.magina.gateway', [StringComparison]::Ordinal)
        }
    }
    return [pscustomobject]@{
        enabled_query_ok = $enabledOk; enabled_raw = $enabledRaw; leading_colon = $leading
        gateway_enabled = $gwEnabled; dumpsys_ok = $dumpsysOk; gateway_bound = $gwBound; gateway_crashed = $gwCrashed
    }
}

function Invoke-GatewayColdStartBootstrap {
    [CmdletBinding()]
    param(
        [string]$AdbCommand = 'adb',
        [AllowEmptyString()][string]$Serial = '',
        [switch]$HasExplicitSerial,
        [ValidateRange(1, 30)][int]$TimeoutSec = 8,
        [ValidateRange(0, 5000)][int]$SettleDelayMs = 500,
        [switch]$ReturnHome,
        [switch]$SkipA11yCheck
    )
    if ($PSBoundParameters.ContainsKey('Serial') -and -not $PSBoundParameters.ContainsKey('HasExplicitSerial')) { $HasExplicitSerial = $true }
    if ($HasExplicitSerial -or -not [string]::IsNullOrEmpty($Serial)) { $Serial = Assert-GatewayValidSerial -Serial $Serial }
    Assert-GatewayLocalAdbServer

    $mk = {
        param([bool]$ok,[string]$st,[string]$msg,[string]$svc='unknown',[bool]$cold=$false,[bool]$retHome=$false,$a11y=$null,[string]$ser='',[string]$hw='',[string]$tt='default')
        [pscustomobject]@{ Ok=$ok; Status=$st; ColdStarted=$cold; ReturnedHome=$retHome; ServiceState=$svc; Message=$msg; Accessibility=$a11y; serial=$ser; hardware_serial=$hw; transport_type=$tt }
    }
    $target = Resolve-GatewayAdbDeviceTarget -AdbCommand $AdbCommand -Serial $Serial -HasExplicitSerial:$HasExplicitSerial
    if (-not $target.Ok) { return & $mk $false $target.Status $target.Message }

    $resolved = $target.Serial
    $id = Get-GatewayLogicalDeviceIdentity -AdbCommand $AdbCommand -Serial $resolved
    $safeSer = if ($id.TransportType -ceq 'wireless' -and $resolved -cmatch "\A$($script:GatewayWirelessEndpointRegex)\z") { '<wireless-endpoint>' } else { $resolved }
    $mkDev = { param([bool]$ok,[string]$st,[string]$msg,[string]$svc='unknown',[bool]$cold=$false,[bool]$retHome=$false,$a11y=$null) & $mk $ok $st $msg $svc $cold $retHome $a11y $safeSer $id.HardwareSerial $id.TransportType }

    if ((Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolved -Arguments @('shell','input','keyevent','KEYCODE_WAKEUP')).ExitCode -ne 0) {
        return & $mkDev $false 'wakeup_failed' '设备唤醒失败（adb shell input keyevent KEYCODE_WAKEUP）'
    }
    $goHome = {
        if (-not $ReturnHome) { return $false }
        return ((Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolved -Arguments @('shell','input','keyevent','KEYCODE_HOME')).ExitCode -eq 0)
    }
    $readA11y = { if ($SkipA11yCheck) { $null } else { Read-GatewayAccessibilityStatusReadOnly -AdbCommand $AdbCommand -Serial $resolved } }

    $initState = Get-GatewayForegroundServiceState -AdbCommand $AdbCommand -Serial $resolved
    if ($initState -ceq 'foreground') {
        $rh = & $goHome
        $msg = if ($rh) { 'GatewayService 已在前台运行，已切回桌面。' } else { 'GatewayService 已在前台运行，无需冷态拉起。' }
        return & $mkDev $true 'already_running' $msg 'foreground' $false $rh (& $readA11y)
    }
    if ($initState -cne 'absent') {
        return & $mkDev $false 'unknown_service_state' "无法确认 GatewayService 处于 absent 或 foreground（当前：$initState），已安全中止。" $initState
    }
    if ((Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolved -Arguments @('shell','am','start','-n','dev.magina.gateway/.MainActivity')).ExitCode -ne 0) {
        return & $mkDev $false 'main_activity_start_failed' '拉起 dev.magina.gateway/.MainActivity 失败，无法建立冷态前台窗口。' 'absent'
    }
    if ($SettleDelayMs -gt 0) { Start-Sleep -Milliseconds $SettleDelayMs }
    if ((Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolved -Arguments @('shell','run-as','dev.magina.gateway','am','start-foreground-service','--user','0','-n','dev.magina.gateway/.GatewayService')).ExitCode -ne 0) {
        return & $mkDev $false 'fgs_start_failed' 'run-as 启动 GatewayService 前台服务失败。' (Get-GatewayForegroundServiceState -AdbCommand $AdbCommand -Serial $resolved)
    }

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec); $finalState = 'absent'
    while ($true) {
        $finalState = Get-GatewayForegroundServiceState -AdbCommand $AdbCommand -Serial $resolved
        if ($finalState -ceq 'foreground' -or [DateTime]::UtcNow -ge $deadline) { break }
        Start-Sleep -Milliseconds 250
    }
    if ($finalState -cne 'foreground') {
        return & $mkDev $false 'start_timeout' "GatewayService 在 ${TimeoutSec}s 内未进入前台运行状态（当前：$finalState）。" $finalState
    }
    $rh = & $goHome
    return & $mkDev $true 'cold_started' '已通过 MainActivity + run-as 拉起 GatewayService（foreground）。' 'foreground' $true $rh (& $readA11y)
}

if ($MyInvocation.InvocationName -ne '.') {
    $res = Invoke-GatewayColdStartBootstrap -AdbCommand $AdbCommand -Serial $Serial -HasExplicitSerial:$SerialWasExplicit `
        -TimeoutSec $TimeoutSec -SettleDelayMs $SettleDelayMs -ReturnHome:$ReturnHome -SkipA11yCheck:$SkipA11yCheck
    if ($Json) { $res | ConvertTo-Json -Depth 6 }
    else {
        Write-Host "[$($res.Status)] $($res.Message)" -ForegroundColor $(if ($res.Ok) { 'Green' } else { 'Red' })
        if ($null -ne $res.Accessibility) {
            $a = $res.Accessibility
            Write-Host ("  无障碍只读状态: enabled={0}, bound={1}, crashed={2}, raw={3}" -f $a.gateway_enabled, $a.gateway_bound, $a.gateway_crashed, $a.enabled_raw) -ForegroundColor DarkGray
        }
    }
    if ($res.Ok) { exit 0 } else { exit 1 }
}
