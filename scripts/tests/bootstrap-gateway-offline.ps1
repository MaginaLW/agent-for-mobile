#Requires -Version 7.5
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)
. (Join-Path $PSScriptRoot 'test-helpers.ps1')

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$scriptPath = Join-Path $repoRoot 'scripts\bootstrap-gateway.ps1'
$pwshPath = (Get-Process -Id $PID).Path
. $scriptPath

$scratch = New-TestScratchDir (Join-Path $repoRoot '.checks') 'bootstrap-gateway-offline'
$savedEnv = Save-TestEnv @('BG_ADB_LOG','BG_ADB_STATE','BG_SVC_STATE_FILE','BG_MAIN_FLAG','BG_MAIN_EXIT','BG_FGS_EXIT','BG_KEEP_ABSENT','BG_REQUIRE_MAIN_FIRST','BG_A11Y_LIST','BG_A11Y_BOUND','BG_A11Y_CRASHED','BG_ADB_DEVICES_MODE','BG_RO_SERIALNO','BG_RO_SERIALNO_FAIL','ADB_SERVER_SOCKET')

try {
    $adbCmd = Join-Path $scratch 'adb.cmd'; $adbLog = Join-Path $scratch 'adb.log'
    $svcFile = Join-Path $scratch 'svc.state'; $mainFlag = Join-Path $scratch 'main.started'
    Set-Content -LiteralPath $adbCmd -Encoding ascii -Value @'
@echo off
setlocal EnableExtensions
>>"%BG_ADB_LOG%" echo %*
if /I "%~1"=="devices" goto :devices
if "%~1"=="-s" (
  if "%~2"=="" exit /b 9
  shift
  shift
)
if "%~1"=="get-state" goto :get_state
if "%~1"=="get-serialno" goto :get_serialno
if "%~1"=="shell" goto :shell
echo unsupported command: %* 1>&2& exit /b 9

:devices
if /I "%BG_ADB_DEVICES_MODE%"=="error" exit /b 1
echo List of devices attached
if /I "%BG_ADB_DEVICES_MODE%"=="empty" exit /b 0
if /I "%BG_ADB_DEVICES_MODE%"=="multiple" (echo FAKE-USB-01	device& echo 192.168.1.50:37123	device& exit /b 0)
if "%BG_ADB_STATE%"=="" (echo FAKE-USB-01	device) else (echo FAKE-USB-01	%BG_ADB_STATE%)
exit /b 0

:get_state
if "%BG_ADB_STATE%"=="" (echo device& exit /b 0)
echo %BG_ADB_STATE%
if "%BG_ADB_STATE%"=="device" exit /b 0
exit /b 1

:get_serialno
if "%BG_RO_SERIALNO%"=="" (echo FAKE-USB-01) else (echo %BG_RO_SERIALNO%)
exit /b 0

:shell
if "%~2"=="getprop" if "%~3"=="ro.serialno" goto :ro_serialno
if "%~2"=="input" exit /b 0
if "%~2"=="dumpsys" if "%~3"=="activity" if "%~4"=="services" goto :svc
if "%~2"=="am" if "%~3"=="start" goto :am_start
if "%~2"=="run-as" if "%~3"=="dev.magina.gateway" if "%~4"=="am" if "%~5"=="start-foreground-service" goto :fgs
if "%~2"=="settings" if "%~3"=="get" if "%~4"=="secure" if "%~5"=="enabled_accessibility_services" goto :a11y_list
if "%~2"=="dumpsys" if "%~3"=="accessibility" goto :a11y_dump
echo unsupported command: %* 1>&2& exit /b 9

:ro_serialno
if "%BG_RO_SERIALNO_FAIL%"=="1" exit /b 1
if "%BG_RO_SERIALNO%"=="" (echo PA2553-HW-SERIAL) else (echo %BG_RO_SERIALNO%)
exit /b 0

:svc
set "CUR_SVC=absent"
if exist "%BG_SVC_STATE_FILE%" set /p CUR_SVC=<"%BG_SVC_STATE_FILE%"
if /I "%CUR_SVC%"=="foreground" (echo   * ServiceRecord{1234 u0 dev.magina.gateway/.GatewayService}& echo     isForeground=true foregroundId=1& exit /b 0)
if /I "%CUR_SVC%"=="unknown" (echo   * ServiceRecord{1234 u0 dev.magina.gateway/.GatewayService}& echo     app=null isForeground=false& exit /b 0)
echo (nothing)
exit /b 0

:am_start
if not "%BG_MAIN_EXIT%"=="" if not "%BG_MAIN_EXIT%"=="0" exit /b %BG_MAIN_EXIT%
if not "%BG_MAIN_FLAG%"=="" >"%BG_MAIN_FLAG%" echo started
exit /b 0

:fgs
if "%BG_REQUIRE_MAIN_FIRST%"=="1" if not exist "%BG_MAIN_FLAG%" exit /b 2
if not "%BG_FGS_EXIT%"=="" if not "%BG_FGS_EXIT%"=="0" exit /b %BG_FGS_EXIT%
if not "%BG_KEEP_ABSENT%"=="1" >"%BG_SVC_STATE_FILE%" echo foreground
exit /b 0

:a11y_list
if "%BG_A11Y_LIST%"=="" (echo :com.baidu.input_vivo/.AutoSendImageService:dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService) else (echo %BG_A11Y_LIST%)
exit /b 0

:a11y_dump
if "%BG_A11Y_BOUND%"=="0" (echo Bound services:{}) else (echo Bound services:{dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService})
if "%BG_A11Y_CRASHED%"=="1" (echo Crashed services:{dev.magina.gateway/.a11y.GatewayA11yService}) else (echo Crashed services:{})
exit /b 0
'@
    $env:BG_ADB_LOG = $adbLog; $env:BG_SVC_STATE_FILE = $svcFile; $env:BG_MAIN_FLAG = $mainFlag
    function Reset-State([string]$SvcState) {
        $env:BG_ADB_STATE='device'; $env:BG_MAIN_EXIT='0'; $env:BG_FGS_EXIT='0'; $env:BG_KEEP_ABSENT='0'; $env:BG_REQUIRE_MAIN_FIRST='1'
        $env:BG_A11Y_LIST=''; $env:BG_A11Y_BOUND='1'; $env:BG_A11Y_CRASHED='0'; $env:BG_ADB_DEVICES_MODE=''; $env:BG_RO_SERIALNO=''; $env:BG_RO_SERIALNO_FAIL='0'; $env:ADB_SERVER_SOCKET=''
        Set-Content -LiteralPath $svcFile -Value $SvcState -NoNewline -Encoding ascii
        Remove-Item -LiteralPath $adbLog, $mainFlag -Force -ErrorAction SilentlyContinue
    }

    Test-Case 'already_running_is_idempotent_without_starting_main_activity' {
        Reset-State 'foreground'
        $r = Invoke-GatewayColdStartBootstrap -AdbCommand $adbCmd -SettleDelayMs 0
        Assert-True ($r.Ok -and $r.Status -ceq 'already_running' -and -not $r.ColdStarted -and $r.Accessibility.leading_colon -and $r.Accessibility.gateway_enabled -and $r.Accessibility.gateway_bound) 'already_running 不符'
        Assert-True ((Get-Content -LiteralPath $adbLog -Raw) -notmatch 'MainActivity|start-foreground-service|settings\s+put') '不应起服或写设置'
    }
    Test-Case 'cold_start_launches_main_activity_then_run_as_fgs' {
        Reset-State 'absent'
        $r = Invoke-GatewayColdStartBootstrap -AdbCommand $adbCmd -SettleDelayMs 0 -TimeoutSec 3
        Assert-True ($r.Ok -and $r.Status -ceq 'cold_started' -and $r.ColdStarted -and -not $r.ReturnedHome -and $r.ServiceState -ceq 'foreground' -and $r.Accessibility.gateway_bound -and -not $r.Accessibility.gateway_crashed) 'cold_started 不符'
        $log = Get-Content -LiteralPath $adbLog -Raw
        $mi = $log.IndexOf('am start -n dev.magina.gateway/.MainActivity', [StringComparison]::Ordinal)
        $fi = $log.IndexOf('run-as dev.magina.gateway am start-foreground-service --user 0 -n dev.magina.gateway/.GatewayService', [StringComparison]::Ordinal)
        Assert-True ($mi -ge 0 -and $fi -gt $mi -and $log -notmatch 'settings\s+(put|delete)') '必须先 MainActivity 再 FGS 且不写设置'
    }
    Test-Case 'return_home_after_cold_start_and_when_already_running' {
        Reset-State 'absent'
        $r1 = Invoke-GatewayColdStartBootstrap -AdbCommand $adbCmd -SettleDelayMs 0 -TimeoutSec 3 -ReturnHome
        Assert-True ($r1.Ok -and $r1.ColdStarted -and $r1.ReturnedHome -and (Get-Content -LiteralPath $adbLog -Raw) -match 'KEYCODE_HOME') '冷启回桌面失败'
        Reset-State 'foreground'
        $r2 = Invoke-GatewayColdStartBootstrap -AdbCommand $adbCmd -SettleDelayMs 0 -ReturnHome
        $l2 = Get-Content -LiteralPath $adbLog -Raw
        Assert-True ($r2.Ok -and $r2.Status -ceq 'already_running' -and -not $r2.ColdStarted -and $r2.ReturnedHome -and $l2 -match 'KEYCODE_HOME' -and $l2 -notmatch 'MainActivity|start-foreground-service|settings\s+put') '热态回桌面失败'
    }
    Test-Case 'unknown_service_and_unauthorized_fail_closed' {
        Reset-State 'unknown'
        $r1 = Invoke-GatewayColdStartBootstrap -AdbCommand $adbCmd -SettleDelayMs 0
        Assert-True (-not $r1.Ok -and $r1.Status -ceq 'unknown_service_state' -and (Get-Content -LiteralPath $adbLog -Raw) -notmatch 'MainActivity|start-foreground-service') 'unknown 未 fail-closed'
        Reset-State 'absent'; $env:BG_ADB_STATE = 'unauthorized'
        $r2 = Invoke-GatewayColdStartBootstrap -AdbCommand $adbCmd -SettleDelayMs 0
        Assert-True (-not $r2.Ok -and $r2.Status -ceq 'device_unavailable') '未授权设备未失败'
    }
    Test-Case 'fgs_failure_or_timeout_returns_nonzero_cli_exit' {
        Reset-State 'absent'; $env:BG_FGS_EXIT = '1'
        $out = & $pwshPath -NoProfile -File $scriptPath -AdbCommand $adbCmd -SettleDelayMs 0 -Json 2>&1
        Assert-True ($LASTEXITCODE -ne 0) 'FGS 失败应非零退出'
        $p = ($out | Out-String) | ConvertFrom-Json -Depth 6
        Assert-True (-not $p.Ok -and $p.Status -ceq 'fgs_start_failed') '应报 fgs_start_failed'
        Reset-State 'absent'; $env:BG_KEEP_ABSENT = '1'
        $rt = Invoke-GatewayColdStartBootstrap -AdbCommand $adbCmd -SettleDelayMs 0 -TimeoutSec 1
        Assert-True (-not $rt.Ok -and $rt.Status -ceq 'start_timeout') '应报 start_timeout'
    }
    Test-Case 'multi_device_fail_fast_and_explicit_wireless_serial_propagation' {
        Reset-State 'foreground'; $env:BG_ADB_DEVICES_MODE = 'multiple'
        $rm = Invoke-GatewayColdStartBootstrap -AdbCommand $adbCmd -SettleDelayMs 0
        Assert-True (-not $rm.Ok -and $rm.Status -ceq 'multiple_devices' -and (Get-Content -LiteralPath $adbLog -Raw) -notmatch '\bshell\b') '多机未 fail-fast'

        Reset-State 'foreground'; $env:BG_ADB_DEVICES_MODE = 'multiple'; $env:BG_RO_SERIALNO = 'PA2553-WIFI-HW'
        $cw = & $pwshPath -NoProfile -File $scriptPath -AdbCommand $adbCmd -Serial '192.168.1.50:37123' -SettleDelayMs 0 -Json 2>&1
        Assert-True ($LASTEXITCODE -eq 0) "显式无线 -Serial 失败：$($cw | Out-String)"
        $jw = ($cw | Out-String); Assert-NotContains $jw '192.168.1.50' 'JSON 不得泄露 IP'
        $ow = $jw | ConvertFrom-Json -Depth 6
        Assert-True ($ow.Ok -and $ow.serial -ceq '<wireless-endpoint>' -and $ow.hardware_serial -ceq 'PA2553-WIFI-HW' -and $ow.transport_type -ceq 'wireless') '无线身份不符'
        $ll = @(Get-Content -LiteralPath $adbLog | Where-Object { $_ })
        Assert-True ($ll.Count -ge 4 -and @($ll | Where-Object { -not $_.StartsWith('-s 192.168.1.50:37123 ', [StringComparison]::Ordinal) }).Count -eq 0) '所有 adb 必须带 -s'

        Assert-Throws { Invoke-GatewayColdStartBootstrap -AdbCommand $adbCmd -Serial '' }
        $env:ADB_SERVER_SOCKET = 'tcp:192.168.1.99:5037'
        Assert-Throws { Invoke-GatewayColdStartBootstrap -AdbCommand $adbCmd -Serial 'FAKE-USB-01' }
    }
    Write-Host "bootstrap gateway offline: $passed passed, 0 failed"
} finally {
    Restore-TestEnv $savedEnv
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}
