#Requires -Version 7.5
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$scriptPath = Join-Path $repoRoot 'scripts\run-daily-readonly.ps1'
$pwshPath = (Get-Process -Id $PID).Path
. $scriptPath

$passed = 0
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Assert-Throws([scriptblock]$Body, [string]$ExpectedPattern) {
    $err = $null
    try { & $Body | Out-Null } catch { $err = $_ }
    Assert-True ($null -ne $err) "预期抛出异常 /$ExpectedPattern/，实际未抛出。"
    Assert-True ($err.Exception.Message -match $ExpectedPattern) "异常消息不匹配 /$ExpectedPattern/：$($err.Exception.Message)"
}
function Test-Case([string]$Name, [scriptblock]$Body) {
    & $Body
    $script:passed++
}

$scratch = Join-Path $repoRoot ('.checks\run-daily-readonly-offline-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $scratch -Force | Out-Null

$savedEnv = @{
    RDR_MOCK_LEDGER        = $env:RDR_MOCK_LEDGER
    RDR_MOCK_DISPATCH_LOG  = $env:RDR_MOCK_DISPATCH_LOG
    RDR_MOCK_BOOTSTRAP_LOG = $env:RDR_MOCK_BOOTSTRAP_LOG
    RDR_MOCK_SCENARIO      = $env:RDR_MOCK_SCENARIO
    RDR_MOCK_BOOT_FAIL     = $env:RDR_MOCK_BOOT_FAIL
    RDR_MOCK_BOOT_COLD     = $env:RDR_MOCK_BOOT_COLD
    RDR_MOCK_BOOT_MALFORMED = $env:RDR_MOCK_BOOT_MALFORMED
    RDR_MOCK_ADB_LOG       = $env:RDR_MOCK_ADB_LOG
    RDR_MOCK_ADB_STATE     = $env:RDR_MOCK_ADB_STATE
    RDR_MOCK_CAPTURE_DIR   = $env:RDR_MOCK_CAPTURE_DIR
    RDR_MOCK_ADB_MULTI     = $env:RDR_MOCK_ADB_MULTI
    RDR_MOCK_RO_SERIALNO   = $env:RDR_MOCK_RO_SERIALNO
}

try {
    $mockDispatch = Join-Path $scratch 'mock-dispatch.ps1'
    $mockBootstrap = Join-Path $scratch 'mock-bootstrap.ps1'
    $mockAdb = Join-Path $scratch 'mock-adb.cmd'
    $ledgerFile = Join-Path $scratch 'ledger.csv'
    $dispatchLog = Join-Path $scratch 'dispatch-calls.jsonl'
    $bootstrapLog = Join-Path $scratch 'bootstrap-calls.jsonl'
    $adbLog = Join-Path $scratch 'adb-calls.log'
    $adbStateFile = Join-Path $scratch 'adb-svc.state'
    $captureDir = Join-Path $scratch 'captured-tasks'
    New-Item -ItemType Directory -Path $captureDir -Force | Out-Null

    $mockAdbBody = @'
@echo off
setlocal EnableExtensions
>>"%RDR_MOCK_ADB_LOG%" echo %*

if /I "%~1"=="devices" goto :do_devices
if "%~1"=="-s" (
  if "%~2"=="" exit /b 9
  shift
  shift
)

if "%~1"=="get-state" (
  echo device
  exit /b 0
)
if "%~1"=="get-serialno" (
  echo FAKE-DAILY-01
  exit /b 0
)
if "%~1"=="shell" goto :do_shell
goto :unsupported

:do_devices
echo List of devices attached
if "%RDR_MOCK_ADB_MULTI%"=="1" (
  echo FAKE-DAILY-01	device
  echo FAKE-DAILY-02	device
  exit /b 0
)
echo FAKE-DAILY-01	device
exit /b 0

:do_shell
if "%~2"=="getprop" if "%~3"=="ro.serialno" (
  if "%RDR_MOCK_RO_SERIALNO%"=="" (
    echo PA2553-HW-DAILY
  ) else (
    echo %RDR_MOCK_RO_SERIALNO%
  )
  exit /b 0
)
if "%~2"=="dumpsys" if "%~3"=="activity" if "%~4"=="services" goto :do_dumpsys_svc
if "%~2"=="run-as" if "%~3"=="dev.magina.gateway" if "%~4"=="am" if "%~5"=="stopservice" goto :do_stopservice
goto :unsupported

:do_stopservice
if not "%RDR_MOCK_ADB_STATE%"=="" >"%RDR_MOCK_ADB_STATE%" echo absent
echo Service stopped
exit /b 255

:do_dumpsys_svc
set "CUR_SVC=absent"
if not "%RDR_MOCK_ADB_STATE%"=="" if exist "%RDR_MOCK_ADB_STATE%" set /p CUR_SVC=<"%RDR_MOCK_ADB_STATE%"
if /I "%CUR_SVC%"=="foreground" goto :svc_fg
echo (nothing)
exit /b 0

:svc_fg
echo   * ServiceRecord{1234 u0 dev.magina.gateway/.GatewayService}
echo     isForeground=true foregroundId=1
exit /b 0

:unsupported
echo unsupported adb command: %* 1>&2
exit /b 9
'@
    Set-Content -LiteralPath $mockAdb -Value $mockAdbBody -Encoding ascii

    $mockDispatchBody = @'
param(
    [string]$TaskFile,
    [string]$Slug,
    [int]$TimeoutMin = 15,
    [string]$Model = '',
    [string]$Serial = '',
    [int]$LocalPort = 0,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

$taskContent = if ($TaskFile -and (Test-Path -LiteralPath $TaskFile -PathType Leaf)) {
    [IO.File]::ReadAllText($TaskFile, [Text.UTF8Encoding]::new($false, $true))
} else { '' }

$capturedCopy = ''
if ($env:RDR_MOCK_CAPTURE_DIR) {
    $capturedCopy = Join-Path $env:RDR_MOCK_CAPTURE_DIR ("{0}-{1}.md" -f $Slug, [guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText($capturedCopy, $taskContent, [Text.UTF8Encoding]::new($false))
}

$callRecord = [ordered]@{
    slug = $Slug
    task_file = $TaskFile
    timeout_min = $TimeoutMin
    model = $Model
    serial = $Serial
    local_port = $LocalPort
    dry_run = [bool]$DryRun
    captured_copy = $capturedCopy
} | ConvertTo-Json -Compress
Add-Content -LiteralPath $env:RDR_MOCK_DISPATCH_LOG -Value $callRecord -Encoding utf8

if ($DryRun) {
    Write-Host "[DryRun] executor=gateway brain=codex slug=$Slug timeout=${TimeoutMin}min"
    exit 0
}

$scenario = if ($env:RDR_MOCK_SCENARIO) { $env:RDR_MOCK_SCENARIO } else { 'all_success' }
$result = 'success'
$failReason = ''
$durS = 15
$turns = 1
$inTok = 40000
$outTok = 200
$cacheRead = 30000
$note = 'executor=gateway'
$obs = "正常只读摘要（$Slug）"
$exitCode = 0
$writeLedger = $true

switch ($scenario) {
    'morning_sensitive' {
        $fakeHex = ('a1b2c3d4' * 4)
        $fakeWinPath = 'X:\MockUser\private\dump.txt'
        $obs = "城市晴 22C；脱敏测试 Bearer secretToken998877 token=$fakeHex 路径 $fakeWinPath 手机 13800138000 验证码 654321"
        $note = "executor=gateway | ref=$fakeHex"
    }
    'normal_fail_clock' {
        if ($Slug -match '-clock-') {
            $result = 'fail'
            $failReason = 'verify-fail'
            $exitCode = 1
            $note = 'executor=gateway | gateway-tool-failure'
            $obs = '时钟首屏核对失败'
        }
    }
    'safety_denied_filemanager' {
        if ($Slug -match '-filemanager-') {
            $result = 'fail'
            $failReason = 'safety-denied'
            $exitCode = 1
            $note = 'executor=gateway | gateway-tool-failure'
            $obs = '命中 E_BLOCKED 安全门拒绝'
        }
    }
    'perm_missing_notifications' {
        if ($Slug -match '-notifications-') {
            $result = 'fail'
            $failReason = 'perm-missing'
            $exitCode = 1
            $note = 'executor=gateway | gateway-tool-failure'
            $obs = '通知读取未授权 E_PERM_MISSING'
        }
    }
    'perm_missing_no_ledger_fallback' {
        if ($Slug -match '-notifications-') {
            $writeLedger = $false
            $result = 'fail'
            $failReason = ''
            $exitCode = 1
            $obs = '工具返回 E_PERM_MISSING 缺少通知监听权限'
        }
    }
    'failfast_timeout_clock' {
        if ($Slug -match '-clock-') {
            $result = 'timeout'
            $failReason = 'dispatch-timeout'
            $exitCode = 1
            $durS = 300
            $obs = '任务超时终止'
        }
    }
    'shopping_paused_jd' {
        if ($Slug -match '-jd-') {
            $result = 'paused'
            $failReason = ''
            $exitCode = 0
            $obs = '账号未登录，需要现场处理登录前置条件'
        }
    }
    'success_mentions_code' {
        $result = 'success'
        $failReason = ''
        $exitCode = 0
        $obs = '未命中 E_PERM_MISSING 且未触发 E_BLOCKED，只读核对完成'
    }
    'fail_xhs' {
        if ($Slug -match '-xhs-') {
            $result = 'fail'
            $failReason = 'verify-fail'
            $exitCode = 1
            $obs = '搜索结果页校验失败'
        }
    }
    'single_session_morning_ok' {
        $turns = 4
        $durS = 31
        $inTok = 68000
        $outTok = 380
        $cacheRead = 48000
        $obs = @(
            '单会话早间聚合摘要：',
            '[ITEM settings | status=success | reason=none] 蓝牙=on, WiFi=on, 电量=85%',
            '[ITEM weather | status=success | reason=none] 当前城市晴 20C',
            '[ITEM calendar | status=success | reason=none] 今日无日程',
            '[ITEM notifications | status=success | reason=none] 活跃通知 2 条'
        ) -join "`n"
    }
    'single_session_safety_short_circuit' {
        $result = 'fail'
        $failReason = 'safety-denied'
        $exitCode = 1
        $durS = 22
        $turns = 2
        $inTok = 45000
        $outTok = 190
        $cacheRead = 25000
        $note = 'executor=gateway | gateway-tool-failure'
        $obs = @(
            '在 weather 阶段命中 E_BLOCKED 安全门拒绝：',
            '[ITEM settings | status=success | reason=none] 蓝牙=on',
            '[ITEM weather | status=fail | reason=safety-denied] 命中 E_BLOCKED 拦截'
        ) -join "`n"
    }
    'single_session_missing_item_report' {
        $result = 'success'
        $failReason = ''
        $exitCode = 0
        $durS = 25
        $turns = 3
        $inTok = 50000
        $outTok = 220
        $cacheRead = 30000
        $obs = @(
            '故意漏报 calendar：',
            '[ITEM settings | status=success | reason=none] 蓝牙=on',
            '[ITEM weather | status=success | reason=none] 晴 20C',
            '[ITEM notifications | status=success | reason=none] 通知 0 条'
        ) -join "`n"
    }
    'single_session_search_ok' {
        $turns = 5
        $durS = 44
        $inTok = 82000
        $outTok = 520
        $cacheRead = 56000
        $obs = @(
            '单会话跨三端关键词只读搜索摘要：',
            '[ITEM xhs | status=success | reason=none] 降噪耳机小红书列表摘要 5 条',
            '[ITEM bili-search | status=success | reason=none] 降噪耳机B站公开视频列表摘要 5 条',
            '[ITEM taobao-search | status=success | reason=none] 降噪耳机淘宝商品列表摘要 5 条'
        ) -join "`n"
    }
}

$traceName = "20261129-100000-$Slug-gateway-codex-leg1.jsonl"
if ($writeLedger) {
    if (-not (Test-Path -LiteralPath $env:RDR_MOCK_LEDGER -PathType Leaf)) {
        Set-Content -LiteralPath $env:RDR_MOCK_LEDGER -Value 'time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason' -Encoding utf8
    }
    $row = "2026-11-29T10:00:00,$Slug,1,codex,$Model,$turns,$inTok,$outTok,$cacheRead,0,,$durS,$result,00000000-0000-0000-0000-000000000001,$traceName,$note,$failReason"
    Add-Content -LiteralPath $env:RDR_MOCK_LEDGER -Value $row -Encoding utf8
}

Write-Host "───── 派单结果：$result（gateway · $turns 轮 · 订阅通道/无 API cost · ${durS}s）─────"
if ($result -ceq 'paused') {
    Write-Host '[AWAIT_CONFIRM]'
    Write-Host '屏幕现状：登录页'
    Write-Host "待处理前置条件：$obs"
    Write-Host '剩余步骤：登录后继续核对'
}
else {
    $outcomeText = if ($result -ceq 'success') { '成功' } else { '失败' }
    Write-Host "结果：$outcomeText"
    Write-Host "步数：$turns"
    Write-Host "关键观察：$obs"
    Write-Host '新坑：无'
}
if ($note) { Write-Host "note: $note" }
if ($failReason) { Write-Host "fail_reason: $failReason" }
Write-Host "trace: $traceName"
exit $exitCode
'@
    Set-Content -LiteralPath $mockDispatch -Value $mockDispatchBody -Encoding utf8

    $mockBootstrapBody = @'
param(
    [string]$Serial = '',
    [switch]$ReturnHome,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

$rec = [ordered]@{
    serial = $Serial
    return_home = [bool]$ReturnHome
    json = [bool]$Json
} | ConvertTo-Json -Compress
Add-Content -LiteralPath $env:RDR_MOCK_BOOTSTRAP_LOG -Value $rec -Encoding utf8

if ($env:RDR_MOCK_BOOT_MALFORMED -ceq '1') {
    Write-Output '{"foo":1}'
    exit 0
}

if ($env:RDR_MOCK_BOOT_FAIL -ceq '1') {
    $obj = [pscustomobject]@{
        Ok = $false
        Status = 'device_unavailable'
        ColdStarted = $false
        ReturnedHome = $false
        ServiceState = 'unknown'
        Message = 'mock device unavailable'
    }
    if ($Json) { $obj | ConvertTo-Json -Depth 4 }
    exit 1
}

$isCold = $false
if ($env:RDR_MOCK_BOOT_COLD -ceq '1') {
    $curSvc = 'absent'
    if ($env:RDR_MOCK_ADB_STATE -and (Test-Path -LiteralPath $env:RDR_MOCK_ADB_STATE -PathType Leaf)) {
        $curSvc = ([IO.File]::ReadAllText($env:RDR_MOCK_ADB_STATE, [Text.Encoding]::ASCII)).Trim()
    }
    if ($curSvc -ine 'foreground') {
        $isCold = $true
        if ($env:RDR_MOCK_ADB_STATE) {
            [IO.File]::WriteAllText($env:RDR_MOCK_ADB_STATE, 'foreground', [Text.Encoding]::ASCII)
        }
    }
}

$okObj = [pscustomobject]@{
    Ok = $true
    Status = if ($isCold) { 'cold_started' } else { 'already_running' }
    ColdStarted = $isCold
    ReturnedHome = [bool]$ReturnHome
    ServiceState = 'foreground'
    Message = if ($isCold) { 'mock cold started' } else { 'mock ok' }
}
if ($Json) { $okObj | ConvertTo-Json -Depth 4 }
exit 0
'@
    Set-Content -LiteralPath $mockBootstrap -Value $mockBootstrapBody -Encoding utf8

    function Reset-MockState(
        [string]$Scenario = 'all_success',
        [bool]$BootFail = $false,
        [bool]$BootCold = $false,
        [string]$InitialSvcState = 'absent',
        [bool]$BootMalformed = $false
    ) {
        $env:RDR_MOCK_LEDGER = $ledgerFile
        $env:RDR_MOCK_DISPATCH_LOG = $dispatchLog
        $env:RDR_MOCK_BOOTSTRAP_LOG = $bootstrapLog
        $env:RDR_MOCK_SCENARIO = $Scenario
        $env:RDR_MOCK_BOOT_FAIL = if ($BootFail) { '1' } else { '0' }
        $env:RDR_MOCK_BOOT_COLD = if ($BootCold) { '1' } else { '0' }
        $env:RDR_MOCK_BOOT_MALFORMED = if ($BootMalformed) { '1' } else { '0' }
        $env:RDR_MOCK_ADB_LOG = $adbLog
        $env:RDR_MOCK_ADB_STATE = $adbStateFile
        $env:RDR_MOCK_CAPTURE_DIR = $captureDir
        $env:RDR_MOCK_ADB_MULTI = '0'
        $env:RDR_MOCK_RO_SERIALNO = ''
        Set-Content -LiteralPath $adbStateFile -Value $InitialSvcState -NoNewline -Encoding ascii
        Remove-Item -LiteralPath $ledgerFile, $dispatchLog, $bootstrapLog, $adbLog -Force -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath $captureDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    }

    function Read-JsonlLog([string]$Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
        return @(Get-Content -LiteralPath $Path -Encoding utf8 |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_ | ConvertFrom-Json })
    }

    Test-Case 'rejects_non_whitelist_write_excluded_and_invalid_args' {
        Reset-MockState
        Assert-Throws { Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot } '必须指定 -Suite'
        Assert-Throws { Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot -Suite 'morning' -Tasks @('weather') } '不能同时指定'
        foreach ($bad in @(
            'm0-1-bluetooth-off',
            'm0-2-wechat-text',
            'm0-4-wechat-screenshot',
            'wechat-send-text',
            'wechat-send-screenshot',
            'wechat-landscape-prepare',
            'p0-safety-allow',
            'kuaishou',
            '快手',
            'zhihu',
            'weibo',
            '../AGENTS.md',
            'unknown-task'
        )) {
            Assert-Throws { Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot -Tasks @($bad) } '拒绝非白名单/写操作任务'
        }
        $registry = Get-DailyReadonlyRegistry
        Assert-True (-not $registry.Contains('kuaishou')) '注册表严禁包含 kuaishou'
        Assert-True ($registry.Contains('douyin')) '注册表应包含 PA2553 实测已装的 douyin'
        Assert-True ($registry.Contains('bili-search') -and $registry.Contains('taobao-search')) '注册表应包含 bili-search 与 taobao-search'
        Assert-True ($registry['bili-search'].SupportsKeyword -and $registry['bili-search'].DefaultKeyword -ceq '东京三日游' -and $registry['bili-search'].AppPackage -ceq 'tv.danmaku.bili') 'bili-search 注册表元数据不符'
        Assert-True ($registry['taobao-search'].SupportsKeyword -and $registry['taobao-search'].DefaultKeyword -ceq '无线鼠标' -and $registry['taobao-search'].AppPackage -ceq 'com.taobao.taobao') 'taobao-search 注册表元数据不符'
        Assert-True (-not $registry.Contains('zhihu') -and -not $registry.Contains('weibo')) '未安装的 zhihu/weibo 不得加入注册表'
        foreach ($k in $registry.Keys) {
            Assert-True ([bool]$registry[$k].Readonly) "注册表任务 $k 必须标记 Readonly=true"
        }
        $suites = Get-DailyReadonlySuites
        Assert-True ((@($suites['social']) -join ',') -ceq 'xhs,bili,douyin') 'social 套餐应为 xhs,bili,douyin'
        Assert-True ((@($suites['search']) -join ',') -ceq 'xhs,bili-search,taobao-search') 'search 套餐应为 xhs,bili-search,taobao-search'
        foreach ($suiteName in @('morning', 'social', 'builtin', 'search')) {
            $planCheck = Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot -Suite $suiteName
            Assert-True ($planCheck.Items.Count -ge 2) "套餐 $suiteName 应至少包含 2 项有效只读任务"
        }
        $shopPlanCheck = Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot -Suite 'shopping'
        Assert-True ($shopPlanCheck.Items.Count -eq 1 -and $shopPlanCheck.Items[0].Key -ceq 'taobao') 'shopping 套餐应仅包含 taobao'
        $explicitShopPlan = Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot -Tasks @('taobao', 'jd')
        Assert-True ($explicitShopPlan.Items.Count -eq 2 -and $explicitShopPlan.Items[1].Key -ceq 'jd') '-Tasks taobao,jd 仍应可显式调度 jd'
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 0) '拒绝非法输入时不得调用 dispatch'
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 0) '拒绝非法输入时不得调用 bootstrap'
    }

    Test-Case 'suite_morning_runs_serially_returns_home_between_ui_apps_and_desensitizes_summary' {
        Reset-MockState -Scenario 'morning_sensitive'
        $summaryDir = Join-Path $scratch 'summary-morning'
        $cliOut = & $pwshPath -NoProfile -File $scriptPath `
            -Suite 'morning' `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryDir 2>&1
        $cliExit = $LASTEXITCODE
        $cliText = ($cliOut | Out-String)
        Assert-True ($cliExit -eq 0) "morning 套餐应成功退出，实际 exit=$cliExit；输出：$cliText"
        Assert-True ($cliText.Contains('日常只读编排汇总', [StringComparison]::Ordinal)) '终端应输出汇总表头'
        Assert-True ($cliText.Contains('weather', [StringComparison]::Ordinal) -and $cliText.Contains('calendar', [StringComparison]::Ordinal)) '终端总览表应包含任务键'

        $dispatches = @(Read-JsonlLog $dispatchLog)
        Assert-True ($dispatches.Count -eq 4) "morning 应派单 4 次，实际 $($dispatches.Count)"
        Assert-True ($dispatches[0].slug -match '^m3-daily-settings-') '第 1 项应为 settings'
        Assert-True ($dispatches[1].slug -match '^m3-daily-weather-') '第 2 项应为 weather'
        Assert-True ($dispatches[2].slug -match '^m3-daily-calendar-') '第 3 项应为 calendar'
        Assert-True ($dispatches[3].slug -match '^m3-daily-notifications-') '第 4 项应为 notifications'
        Assert-True ($dispatches[0].timeout_min -eq 5) '默认 TimeoutMin 应为 5'

        # 批次前置预热 1 次 + weather -> calendar 切换不同 UI App 1 次，共应调 2 次 bootstrap
        $boots = @(Read-JsonlLog $bootstrapLog)
        Assert-True ($boots.Count -eq 2) "morning 批次预热 + weather->calendar 应调 2 次 bootstrap，实际 $($boots.Count)"
        Assert-True ($boots[0].return_home -and $boots[0].json) '批次预热 bootstrap 必须传 -ReturnHome -Json'
        Assert-True ($boots[1].return_home -and $boots[1].json) '任务间 bootstrap 必须传 -ReturnHome -Json'

        $mdFiles = @(Get-ChildItem -LiteralPath $summaryDir -Filter 'daily-*-morning.md' -File)
        Assert-True ($mdFiles.Count -eq 1) "应写入 1 份 daily-*-morning.md 简报，实际 $($mdFiles.Count)"
        $mdText = Get-Content -LiteralPath $mdFiles[0].FullName -Raw -Encoding utf8
        $fakeHex = ('a1b2c3d4' * 4)
        Assert-True (-not $mdText.Contains($fakeHex, [StringComparison]::Ordinal)) '简报不得泄露 32 位裸 hex token'
        Assert-True (-not $mdText.Contains('secretToken998877', [StringComparison]::Ordinal)) '简报不得泄露 Bearer 凭据'
        Assert-True (-not $mdText.Contains('X:\MockUser', [StringComparison]::Ordinal)) '简报不得泄露本机绝对路径'
        Assert-True (-not $mdText.Contains('13800138000', [StringComparison]::Ordinal)) '简报不得泄露明文手机号'
        Assert-True (-not $mdText.Contains('654321', [StringComparison]::Ordinal)) '简报不得泄露明文验证码'
        Assert-True ($mdText.Contains('<redacted-hex>', [StringComparison]::Ordinal) -and $mdText.Contains('Bearer <redacted>', [StringComparison]::Ordinal)) '简报应保留脱敏占位标记'
        Assert-True ($mdText.Contains('成功 **4**', [StringComparison]::Ordinal)) '简报应汇总成功计数'
        Assert-True ($mdText.Contains('未执行 **0**', [StringComparison]::Ordinal)) '简报应显式区分未执行计数'
        Assert-True ($mdText.Contains('borrowed_existing', [StringComparison]::Ordinal)) '简报应记录网关生命周期'
    }

    Test-Case 'return_home_between_tasks_respects_flag_and_same_app_dedup' {
        Reset-MockState
        $summaryOff = Join-Path $scratch 'summary-nohome'
        $runOff = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('filemanager', 'notes') `
            -ReturnHomeBetweenTasks:$false `
            -ManageGatewayLifecycle:$false `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryOff
        Assert-True $runOff.Ok '关闭 ReturnHomeBetweenTasks 时任务应成功'
        Assert-True ($runOff.GatewayLifecycle -ceq 'managed_per_task') '关闭 ManageGatewayLifecycle 时状态应为 managed_per_task'
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 0) '-ReturnHomeBetweenTasks:$false 不得调用 bootstrap'

        Reset-MockState
        $summaryOn = Join-Path $scratch 'summary-home-on'
        $runOn = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('filemanager', 'notes') `
            -ManageGatewayLifecycle:$false `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryOn
        Assert-True $runOn.Ok '默认 ReturnHomeBetweenTasks 应成功'
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 1) 'filemanager -> notes 切换不同 App 应调用 1 次 bootstrap'
        Assert-True ($runOn.Results[1].BootstrapInvoked -and $runOn.Results[1].ReturnedHome) 'notes 前应记录已回桌面'

        Reset-MockState
        $summarySame = Join-Path $scratch 'summary-same-app'
        $runSame = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('weather', 'weather') `
            -ManageGatewayLifecycle:$false `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summarySame
        Assert-True $runSame.Ok '同 App 连续任务应成功'
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 0) '相同 App 之间不应多余调用 bootstrap'
        Assert-True ($runSame.Results[0].Slug -cne $runSame.Results[1].Slug) '重复任务键应生成唯一 slug'
    }

    Test-Case 'keyword_parameterizes_xhs_in_checks_and_cleans_up_even_on_failure' {
        Reset-MockState -Scenario 'all_success'
        $summaryKw = Join-Path $scratch 'summary-kw'
        $checksDir = Join-Path $repoRoot '.checks'
        $beforeTmp = @(Get-ChildItem -LiteralPath $checksDir -Filter 'daily-task-*-xhs.md' -ErrorAction SilentlyContinue)

        $runKw = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('xhs', 'bili') `
            -Keyword '京都红叶' `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryKw
        Assert-True $runKw.Ok '带 -Keyword 的 xhs 任务应成功'
        $dispatches = @(Read-JsonlLog $dispatchLog)
        Assert-True ($dispatches.Count -eq 2) '应派单 xhs 与 bili 共 2 次'
        $xhsCall = $dispatches[0]
        Assert-True ($xhsCall.task_file -match '\.checks[\\/]daily-task-[0-9a-f]+-xhs\.md$') "xhs 应使用 .checks 临时任务卡，实际：$($xhsCall.task_file)"
        Assert-True (-not (Test-Path -LiteralPath $xhsCall.task_file)) 'xhs 临时任务卡必须在 finally 清理'
        $capturedXhs = Get-Content -LiteralPath $xhsCall.captured_copy -Raw -Encoding utf8
        $encodedKw = [Uri]::EscapeDataString('京都红叶')
        Assert-True ($capturedXhs.Contains('"keyword": "京都红叶"', [StringComparison]::Ordinal)) '临时卡应替换宏 params keyword'
        Assert-True ($capturedXhs.Contains($encodedKw, [StringComparison]::Ordinal)) '临时卡应替换深链 URL 编码关键词'
        Assert-True (-not $capturedXhs.Contains('东京三日游', [StringComparison]::Ordinal)) '临时卡不应残留旧默认关键词'
        Assert-True (-not $capturedXhs.Contains('%E4%B8%9C%E4%BA%AC%E4%B8%89%E6%97%A5%E6%B8%B8', [StringComparison]::Ordinal)) '临时卡不应残留旧深链编码'

        # 失败并短路时同样必须在 finally 清理临时文件
        Reset-MockState -Scenario 'fail_xhs'
        $summaryKwFail = Join-Path $scratch 'summary-kw-fail'
        $runKwFail = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('xhs', 'bili') `
            -Keyword '大阪美食' `
            -FailFast `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryKwFail
        Assert-True (-not $runKwFail.Ok) '失败场景应返回 Ok=false'
        $failDispatches = @(Read-JsonlLog $dispatchLog)
        Assert-True ($failDispatches.Count -eq 1) 'FailFast 下 xhs 失败后不应派单 bili'
        Assert-True (-not (Test-Path -LiteralPath $failDispatches[0].task_file)) '失败短路路径也必须在 finally 清理 .checks 临时文件'

        $afterTmp = @(Get-ChildItem -LiteralPath $checksDir -Filter 'daily-task-*-xhs.md' -ErrorAction SilentlyContinue)
        Assert-True ($afterTmp.Count -eq $beforeTmp.Count) '.checks 下不得残留 daily-task-*-xhs.md'

        # 非法关键词（含换行/过长）应被拒绝
        Assert-Throws {
            New-DailyParameterizedTaskFile -SourcePath (Join-Path $repoRoot 'scripts\tasks\m0-3-xhs-summary.md') `
                -TempDir $checksDir -TaskKey 'xhs' -DefaultKeyword '东京三日游' -Keyword "line1`nline2"
        } '换行或控制字符'
    }

    Test-Case 'normal_failure_never_retries_and_continues_without_failfast' {
        Reset-MockState -Scenario 'normal_fail_clock'
        $summaryCont = Join-Path $scratch 'summary-continue'
        $run = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('weather', 'clock', 'calendar') `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryCont
        Assert-True (-not $run.Ok) '含失败项时整体 Ok 应为 false'
        $dispatches = @(Read-JsonlLog $dispatchLog)
        Assert-True ($dispatches.Count -eq 3) "普通失败不重试且继续后续，总派单应为 3，实际 $($dispatches.Count)"
        Assert-True ($run.Results[0].Result -ceq 'success') 'weather 应成功'
        Assert-True ($run.Results[1].Result -ceq 'fail' -and $run.Results[1].FailReason -ceq 'verify-fail') 'clock 应记录 verify-fail'
        Assert-True ($run.Results[2].Result -ceq 'success') 'calendar 应继续执行并成功'
        Assert-True ([string]::IsNullOrWhiteSpace($run.ShortCircuitReason)) '普通失败且未开 -FailFast 不应短路'
    }

    Test-Case 'safety_denied_and_perm_missing_unconditionally_short_circuit_without_failfast' {
        # 1) safety-denied
        Reset-MockState -Scenario 'safety_denied_filemanager'
        $summarySafety = Join-Path $scratch 'summary-safety'
        $cliOut1 = & $pwshPath -NoProfile -File $scriptPath `
            -Tasks 'weather,filemanager,notes,clock' `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summarySafety 2>&1
        Assert-True ($LASTEXITCODE -eq 1) '命中 safety-denied 应以退出码 1 结束'
        $d1 = @(Read-JsonlLog $dispatchLog)
        Assert-True ($d1.Count -eq 2) "safety-denied 后严禁重试或继续后续，应仅派单 2 次，实际 $($d1.Count)"
        $md1 = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $summarySafety -Filter 'daily-*.md' | Select-Object -First 1).FullName -Raw -Encoding utf8
        Assert-True ($md1.Contains('safety-short-circuit:filemanager(safety-denied)', [StringComparison]::Ordinal)) '简报应记录 safety-denied 短路原因'
        Assert-True ($md1.Contains('short-circuited-by-safety-denied', [StringComparison]::Ordinal)) '简报应标记后续任务因 safety-denied 跳过'

        # 2) perm-missing（来自台账）
        Reset-MockState -Scenario 'perm_missing_notifications'
        $summaryPerm = Join-Path $scratch 'summary-perm'
        $runPerm = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('notifications', 'weather', 'calendar') `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryPerm
        Assert-True (-not $runPerm.Ok) 'perm-missing 整体 Ok 应为 false'
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 1) 'perm-missing 后不得派单后续任务'
        Assert-True ($runPerm.Results[1].Result -ceq 'skipped' -and $runPerm.Results[1].FailReason -ceq 'short-circuited-by-perm-missing') 'weather 应被 perm-missing 短路'
        Assert-True ($runPerm.Results[2].Result -ceq 'skipped' -and $runPerm.Results[2].FailReason -ceq 'short-circuited-by-perm-missing') 'calendar 应被 perm-missing 短路'

        # 3) perm-missing（无台账行时从输出 E_PERM_MISSING 兜底识别）
        Reset-MockState -Scenario 'perm_missing_no_ledger_fallback'
        $summaryPermFb = Join-Path $scratch 'summary-perm-fb'
        $runPermFb = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('notifications', 'weather') `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryPermFb
        Assert-True (-not $runPermFb.Ok) '输出兜底识别 E_PERM_MISSING 应失败'
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 1) '兜底 E_PERM_MISSING 也必须短路后续任务'
        Assert-True ($runPermFb.Results[1].Result -ceq 'skipped') 'weather 应被跳过'
    }

    Test-Case 'fail_fast_short_circuits_generic_failure_preserves_paused_and_no_false_positive_on_success' {
        # FailFast on generic timeout
        Reset-MockState -Scenario 'failfast_timeout_clock'
        $summaryFf = Join-Path $scratch 'summary-ff'
        $runFf = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('weather', 'clock', 'calendar') `
            -FailFast `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryFf
        Assert-True (-not $runFf.Ok) 'FailFast 命中 timeout 应返回 Ok=false'
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 2) 'FailFast 应跳过 calendar'
        Assert-True ($runFf.Results[2].Result -ceq 'skipped' -and $runFf.Results[2].FailReason -ceq 'fail-fast-skipped') 'calendar 应标记 fail-fast-skipped'

        # paused (exit 0) 不触发 FailFast
        Reset-MockState -Scenario 'shopping_paused_jd'
        $summaryShop = Join-Path $scratch 'summary-shop'
        $runShop = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('taobao', 'jd') `
            -FailFast `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryShop
        Assert-True $runShop.Ok 'taobao success + jd paused 不应失败'
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 2) '-Tasks taobao,jd 应完成 2 项'
        Assert-True ($runShop.Results[1].Result -ceq 'paused') 'jd 应记录 paused'

        # 成功输出里提及 E_PERM_MISSING/E_BLOCKED 不得误判短路
        Reset-MockState -Scenario 'success_mentions_code'
        $summaryNoFp = Join-Path $scratch 'summary-nofp'
        $runNoFp = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('settings', 'weather') `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryNoFp
        Assert-True $runNoFp.Ok '成功观察文本提及错误码不得误触发短路'
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 2) '两项均应执行完成'

        # 任务间 bootstrap 失败配合 -FailFast 应安全短路（关闭批次级管理以隔离任务间行为）
        Reset-MockState -Scenario 'all_success' -BootFail $true
        $summaryBootFail = Join-Path $scratch 'summary-bootfail'
        $runBootFail = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('weather', 'clock', 'calendar') `
            -ManageGatewayLifecycle:$false `
            -FailFast `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryBootFail 3>$null
        Assert-True (-not $runBootFail.Ok) 'bootstrap 失败配合 -FailFast 应返回 Ok=false'
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 1) '回桌面失败且 FailFast 时不应继续派单 clock/calendar'
        Assert-True ($runBootFail.Results[1].Result -ceq 'skipped' -and $runBootFail.Results[1].FailReason -ceq 'bootstrap-failed') 'clock 应标记 bootstrap-failed'
    }

    Test-Case 'dry_run_integrates_real_dispatch_without_bootstrap_or_summary_side_effects' {
        Reset-MockState
        $summaryDry = Join-Path $scratch 'summary-dryrun'
        $dryOut = & $pwshPath -NoProfile -File $scriptPath `
            -Suite 'morning' `
            -DryRun `
            -BootstrapScriptPath $mockBootstrap `
            -SummaryDir $summaryDry 2>&1
        Assert-True ($LASTEXITCODE -eq 0) "真实 dispatch -DryRun 集成应成功，exit=$LASTEXITCODE；输出：$($dryOut | Out-String)"
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 0) 'DryRun 不得调用 bootstrap-gateway.ps1'
        Assert-True (-not (Test-Path -LiteralPath $summaryDry)) 'DryRun 不得写入简报目录'

        $drySocialOut = & $pwshPath -NoProfile -File $scriptPath `
            -Suite 'social' `
            -Keyword '大阪美食' `
            -DryRun `
            -BootstrapScriptPath $mockBootstrap `
            -SummaryDir $summaryDry 2>&1
        Assert-True ($LASTEXITCODE -eq 0) "social -Keyword -DryRun 应成功，exit=$LASTEXITCODE；输出：$($drySocialOut | Out-String)"
        $leftover = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot '.checks') -Filter 'daily-task-*.md' -ErrorAction SilentlyContinue)
        Assert-True ($leftover.Count -eq 0) 'DryRun 带 -Keyword 后不得残留临时文件'
    }

    Test-Case 'batch_cold_start_owns_and_stops_gateway_service_ignoring_exit_255' {
        Reset-MockState -Scenario 'all_success' -BootCold $true -InitialSvcState 'absent'
        $summaryCold = Join-Path $scratch 'summary-cold-start'
        $runCold = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('weather', 'calendar') `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryCold
        Assert-True $runCold.Ok '冷态起服批次应成功'
        Assert-True ($runCold.BatchId -ceq "daily-$($runCold.RunStamp)-$($runCold.Tag)") 'BatchId 格式不符'
        Assert-True ($runCold.GatewayLifecycle -ceq 'cold_started_and_stopped') "冷态起服后应停服并验证，实际：$($runCold.GatewayLifecycle)"
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 2) 'weather 与 calendar 均应派单'
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 2) '应执行 1 次前置冷起服 + 1 次任务间回桌面'
        Assert-True (Test-Path -LiteralPath $adbLog -PathType Leaf) '冷态起服结束必须调用 mock-adb 停服'
        $adbLines = @(Get-Content -LiteralPath $adbLog -Encoding ascii)
        $stopCalls = @($adbLines | Where-Object { $_ -match 'am stopservice' })
        $dumpsysCalls = @($adbLines | Where-Object { $_ -match 'dumpsys activity services' })
        Assert-True ($stopCalls.Count -eq 1) "归属冷起服的服务应精确停服 1 次，实际 $($stopCalls.Count)"
        Assert-True ($dumpsysCalls.Count -ge 1) '停服后应轮询 dumpsys 验证 absent'
        $mdCold = Get-Content -LiteralPath $runCold.SummaryPath -Raw -Encoding utf8
        Assert-True ($mdCold.Contains($runCold.BatchId, [StringComparison]::Ordinal)) '简报应包含 BatchId'
        Assert-True ($mdCold.Contains('cold_started_and_stopped', [StringComparison]::Ordinal)) '简报应记录 cold_started_and_stopped'
    }

    Test-Case 'batch_hot_borrow_already_running_never_stops_existing_service' {
        Reset-MockState -Scenario 'all_success' -BootCold $false -InitialSvcState 'foreground'
        $summaryHot = Join-Path $scratch 'summary-hot-borrow'
        $runHot = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('weather', 'calendar') `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryHot
        Assert-True $runHot.Ok '热借用现有网关服务时批次应成功'
        Assert-True ($runHot.GatewayLifecycle -ceq 'borrowed_existing') "热借用生命周期应为 borrowed_existing，实际：$($runHot.GatewayLifecycle)"
        $stopCount = if (Test-Path -LiteralPath $adbLog -PathType Leaf) {
            @(Get-Content -LiteralPath $adbLog -Encoding ascii | Where-Object { $_ -match 'stopservice' }).Count
        } else { 0 }
        Assert-True ($stopCount -eq 0) "借用既有服务不得调用 stopservice，实际 $stopCount"
        $mdHot = Get-Content -LiteralPath $runHot.SummaryPath -Raw -Encoding utf8
        Assert-True ($mdHot.Contains('borrowed_existing', [StringComparison]::Ordinal)) '简报应记录 borrowed_existing'
    }

    Test-Case 'batch_prewarm_failure_aborts_without_dispatch_and_writes_not_executed_summary' {
        Reset-MockState -Scenario 'all_success' -BootFail $true
        $summaryPrewarmFail = Join-Path $scratch 'summary-prewarm-fail'
        $cliOut = & $pwshPath -NoProfile -File $scriptPath `
            -Tasks 'settings,weather,calendar' `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryPrewarmFail 2>&1
        $cliExit = $LASTEXITCODE
        Assert-True ($cliExit -eq 1) "前置预热失败 CLI 应以退出码 1 结束，实际 $cliExit"
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 1) '前置预热失败只应调用 1 次 bootstrap'
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 0) '前置预热失败后不得调用 dispatch'
        $mdFiles = @(Get-ChildItem -LiteralPath $summaryPrewarmFail -Filter 'daily-*.md' -File)
        Assert-True ($mdFiles.Count -eq 1) '前置预热失败也必须写入简报'
        $mdFail = Get-Content -LiteralPath $mdFiles[0].FullName -Raw -Encoding utf8
        Assert-True ($mdFail.Contains('bootstrap_failed', [StringComparison]::Ordinal)) '简报应记录 bootstrap_failed'
        Assert-True ($mdFail.Contains('batch-bootstrap-failed', [StringComparison]::Ordinal)) '简报应记录 batch-bootstrap-failed'
        Assert-True ($mdFail.Contains('未执行 **3**', [StringComparison]::Ordinal)) '简报应单独汇总 未执行 **3**'
        Assert-True ($mdFail.Contains('失败 **0**', [StringComparison]::Ordinal)) 'not_executed 不得混入 失败 计数'
    }

    Test-Case 'mid_batch_safety_short_circuit_still_stops_cold_started_gateway_service' {
        Reset-MockState -Scenario 'safety_denied_filemanager' -BootCold $true -InitialSvcState 'absent'
        $summaryMidStop = Join-Path $scratch 'summary-mid-shortcircuit-stop'
        $runMid = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('weather', 'filemanager', 'notes') `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryMidStop
        Assert-True (-not $runMid.Ok) '命中 safety-denied 时批次应失败'
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 2) 'safety-denied 短路后不得重试或继续 notes'
        Assert-True ($runMid.Results[2].Result -ceq 'skipped') 'notes 应标记为 skipped'
        Assert-True ($runMid.GatewayLifecycle -ceq 'cold_started_and_stopped') "中途短路后仍必须清理冷起服网关，实际：$($runMid.GatewayLifecycle)"
        Assert-True (Test-Path -LiteralPath $adbLog -PathType Leaf) '中途短路清理必须调用 mock-adb'
        $stopCalls = @(Get-Content -LiteralPath $adbLog -Encoding ascii | Where-Object { $_ -match 'am stopservice' })
        Assert-True ($stopCalls.Count -eq 1) "中途短路后仍应精确停服 1 次，实际 $($stopCalls.Count)"
    }

    Test-Case 'batch_lock_contention_fails_fast_before_bootstrap_or_dispatch' {
        Reset-MockState -Scenario 'all_success'
        $customLock = Join-Path $scratch 'custom-batch.lock'
        $summaryLock = Join-Path $scratch 'summary-lock'
        $holderStream = [IO.File]::Open($customLock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            Assert-Throws {
                Invoke-DailyReadonlyOrchestration `
                    -RepoRoot $repoRoot `
                    -Tasks @('settings') `
                    -BatchLockPath $customLock `
                    -AdbCommand $mockAdb `
                    -DispatchScriptPath $mockDispatch `
                    -BootstrapScriptPath $mockBootstrap `
                    -LedgerPath $ledgerFile `
                    -SummaryDir $summaryLock
            } '已有另一个日常只读编排批次正在运行'
            Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 0) '锁冲突快速失败前不得调用 bootstrap'
            Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 0) '锁冲突快速失败前不得调用 dispatch'
        }
        finally {
            $holderStream.Dispose()
        }

        # 持锁方释放后，编排完成后应释放句柄（保留锁文件）且调用方立即可重新独占获取该锁
        Reset-MockState -Scenario 'all_success'
        $runAfterLock = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('settings') `
            -BatchLockPath $customLock `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryLock
        Assert-True $runAfterLock.Ok '锁释放后批次应正常运行成功'
        Assert-True (Test-Path -LiteralPath $customLock -PathType Leaf) '批锁文件应在磁盘保留，依赖 OS 独占句柄判锁而非删文件'
        $reacquired = $null
        try {
            $reacquired = [IO.File]::Open($customLock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            Assert-True ($null -ne $reacquired) '编排完成后应可立即重新独占获取批锁'
        }
        finally {
            if ($null -ne $reacquired) { $reacquired.Dispose() }
        }
    }

    Test-Case 'batch_prewarm_malformed_json_fails_safely_under_strict_mode' {
        Reset-MockState -Scenario 'all_success' -BootMalformed $true
        $summaryMalformed = Join-Path $scratch 'summary-malformed-boot'
        $runMalformed = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('settings', 'weather') `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryMalformed
        Assert-True (-not $runMalformed.Ok) '畸形 bootstrap JSON 应安全判定失败而非抛 PropertyNotFoundException'
        Assert-True ($runMalformed.GatewayLifecycle -ceq 'bootstrap_failed') "畸形 JSON 生命周期应为 bootstrap_failed，实际：$($runMalformed.GatewayLifecycle)"
        Assert-True ($runMalformed.ShortCircuitReason -ceq 'batch-bootstrap-failed:invalid-bootstrap-json') "短路原因不符：$($runMalformed.ShortCircuitReason)"
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 0) '畸形 bootstrap JSON 不得进入派单'
        Assert-True ($runMalformed.Results.Count -eq 2) '所有计划项均应记录为 not_executed'
        foreach ($r in $runMalformed.Results) {
            Assert-True ($r.Result -ceq 'not_executed' -and $r.FailReason -ceq 'batch-bootstrap-failed') "预期 not_executed/batch-bootstrap-failed，实际 $($r.Result)/$($r.FailReason)"
        }
    }

    Test-Case 'dry_run_skips_lock_bootstrap_and_summary' {
        Reset-MockState -Scenario 'all_success' -BootCold $true
        $dryLock = Join-Path $scratch 'dryrun-should-not-exist.lock'
        $summaryDryOnly = Join-Path $scratch 'summary-dryrun-case'
        $runDry = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('settings', 'weather') `
            -DryRun `
            -BatchLockPath $dryLock `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryDryOnly
        Assert-True $runDry.Ok 'DryRun 编排应成功'
        Assert-True ($runDry.GatewayLifecycle -ceq 'dry_run') "DryRun 生命周期应为 dry_run，实际：$($runDry.GatewayLifecycle)"
        Assert-True (-not (Test-Path -LiteralPath $dryLock)) 'DryRun 不得创建批锁文件'
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 0) 'DryRun 不得调用 bootstrap'
        Assert-True (-not (Test-Path -LiteralPath $summaryDryOnly)) 'DryRun 不得写入简报目录'

        # -DryRun -JsonSummary 同样零写入
        $summaryDryJson = Join-Path $scratch 'summary-dryrun-json'
        $runDryJson = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('settings', 'weather') `
            -DryRun `
            -JsonSummary `
            -BatchLockPath $dryLock `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryDryJson
        Assert-True $runDryJson.Ok '-DryRun -JsonSummary 应成功'
        Assert-True ($runDryJson.JsonSummaryFileName -match '^daily-\d{8}-\d{6}-settings-weather\.json$') "DryRun JsonSummaryFileName 不符：$($runDryJson.JsonSummaryFileName)"
        Assert-True ($runDryJson.JsonSummaryPath -ceq '') 'DryRun JsonSummaryPath 必须为空'
        Assert-True (-not (Test-Path -LiteralPath $summaryDryJson)) '-DryRun -JsonSummary 不得写入磁盘目录'
    }

    Test-Case 'json_summary_writes_desensitized_utf8_no_bom_and_conserves_totals' {
        Reset-MockState -Scenario 'morning_sensitive' -BootCold $true -InitialSvcState 'absent'
        $summaryJsonDir = Join-Path $scratch 'summary-json-morning'
        $cliOut = & $pwshPath -NoProfile -File $scriptPath `
            -Suite 'morning' `
            -JsonSummary `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryJsonDir 2>&1
        Assert-True ($LASTEXITCODE -eq 0) "-JsonSummary morning CLI 应成功退出，exit=$LASTEXITCODE；输出：$($cliOut | Out-String)"
        Assert-True (($cliOut | Out-String).Contains('JSON 简报已写入：', [StringComparison]::Ordinal)) 'CLI 应提示 JSON 简报已写入'

        $jsonFiles = @(Get-ChildItem -LiteralPath $summaryJsonDir -Filter 'daily-*-morning.json' -File)
        Assert-True ($jsonFiles.Count -eq 1) "应写入 1 份 daily-*-morning.json，实际 $($jsonFiles.Count)"
        $rawBytes = [IO.File]::ReadAllBytes($jsonFiles[0].FullName)
        Assert-True ($rawBytes.Length -ge 3 -and -not ($rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)) 'JSON 简报必须为 UTF-8 无 BOM'

        $jsonText = [Text.UTF8Encoding]::new($false, $true).GetString($rawBytes)
        $fakeHex = ('a1b2c3d4' * 4)
        Assert-True (-not $jsonText.Contains($fakeHex, [StringComparison]::Ordinal)) 'JSON 简报不得泄露 32 位裸 hex token'
        Assert-True (-not $jsonText.Contains('secretToken998877', [StringComparison]::Ordinal)) 'JSON 简报不得泄露 Bearer 凭据'
        Assert-True (-not $jsonText.Contains('X:\MockUser', [StringComparison]::Ordinal)) 'JSON 简报不得泄露本机绝对路径'
        Assert-True (-not $jsonText.Contains('13800138000', [StringComparison]::Ordinal)) 'JSON 简报不得泄露明文手机号'
        Assert-True (-not $jsonText.Contains('654321', [StringComparison]::Ordinal)) 'JSON 简报不得泄露明文验证码'

        $parsed = $jsonText | ConvertFrom-Json -Depth 8
        Assert-True ($parsed.schema_version -eq 1) "schema_version 应为 1，实际 $($parsed.schema_version)"
        Assert-True ($parsed.ok -eq $true) 'morning 全部成功时 ok 应为 true'
        Assert-True ($parsed.gateway_lifecycle -ceq 'cold_started_and_stopped') "gateway_lifecycle 不符：$($parsed.gateway_lifecycle)"
        Assert-True ($parsed.totals.planned -eq 4 -and $parsed.totals.executed -eq 4 -and $parsed.totals.success -eq 4 -and $parsed.totals.fail -eq 0 -and $parsed.totals.paused -eq 0 -and $parsed.totals.skipped -eq 0 -and $parsed.totals.not_executed -eq 0) 'morning totals 计数不符'
        Assert-True ($parsed.totals.total_in_tok -eq 160000 -and $parsed.totals.total_out_tok -eq 800) 'morning totals token 汇总不符'
        Assert-True ($parsed.items.Count -eq 4) 'morning items 应有 4 项'
        $expectedItemKeys = @('index', 'key', 'name', 'slug', 'result', 'fail_reason', 'dur_s', 'turns', 'in_tok', 'out_tok', 'cache_read', 'returned_home', 'exit_code', 'note')
        foreach ($it in $parsed.items) {
            $propNames = @($it.PSObject.Properties.Name)
            Assert-True ($null -eq $it.PSObject.Properties['observation']) 'JSON items 不得包含 observation 正文'
            Assert-True ($null -eq $it.PSObject.Properties['trace_file']) 'JSON items 不得包含 trace_file'
            foreach ($reqProp in $expectedItemKeys) {
                Assert-True ($reqProp -in $propNames) "JSON item 缺少字段：$reqProp"
            }
            Assert-True ($it.note.Contains('<redacted-hex>', [StringComparison]::Ordinal)) 'JSON item.note 应保留脱敏占位符'
        }

        # 短路失败（ok=false）与 totals 守恒 + 返回对象字段核验
        Reset-MockState -Scenario 'safety_denied_filemanager'
        $summaryShortJson = Join-Path $scratch 'summary-json-shortcircuit'
        $runShort = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('weather', 'filemanager', 'notes') `
            -JsonSummary `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryShortJson
        Assert-True (-not $runShort.Ok) '安全短路批次 Ok 应为 false'
        Assert-True ($runShort.JsonSummaryFileName -ceq "daily-$($runShort.RunStamp)-$($runShort.Tag).json") 'JsonSummaryFileName 不符'
        Assert-True ((Test-Path -LiteralPath $runShort.JsonSummaryPath -PathType Leaf)) 'JsonSummaryPath 文件应存在'
        $shortParsed = Get-Content -LiteralPath $runShort.JsonSummaryPath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 8
        Assert-True ($shortParsed.ok -eq $false) '安全短路 JSON ok 应为 false'
        Assert-True ($shortParsed.short_circuit_reason -ceq 'safety-short-circuit:filemanager(safety-denied)') "short_circuit_reason 不符：$($shortParsed.short_circuit_reason)"
        $t = $shortParsed.totals
        Assert-True ($t.planned -eq 3 -and $t.executed -eq 2 -and $t.success -eq 1 -and $t.fail -eq 1 -and $t.paused -eq 0 -and $t.skipped -eq 1 -and $t.not_executed -eq 0) '安全短路 totals 守恒不符'
        Assert-True ($t.planned -eq ($t.executed + $t.skipped + $t.not_executed)) 'totals planned 守恒公式不成立'
        Assert-True ($t.executed -eq ($t.success + $t.fail + $t.paused)) 'totals executed 守恒公式不成立'

        # 预热失败（not_executed）+ 锁冲突不写 JSON
        Reset-MockState -Scenario 'all_success' -BootFail $true
        $summaryBootJson = Join-Path $scratch 'summary-json-bootfail'
        $runBootJson = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Tasks @('settings', 'weather', 'calendar') `
            -JsonSummary `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summaryBootJson
        Assert-True (-not $runBootJson.Ok) '预热失败 Ok 应为 false'
        $bootParsed = Get-Content -LiteralPath $runBootJson.JsonSummaryPath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 8
        Assert-True ($bootParsed.ok -eq $false) '预热失败 JSON ok 应为 false'
        Assert-True ($bootParsed.totals.planned -eq 3 -and $bootParsed.totals.executed -eq 0 -and $bootParsed.totals.not_executed -eq 3 -and $bootParsed.totals.fail -eq 0) '预热失败 totals 统计不符'

        Reset-MockState -Scenario 'all_success'
        $jsonLock = Join-Path $scratch 'json-contention.lock'
        $summaryLockJson = Join-Path $scratch 'summary-json-lockfail'
        $lockHolder = [IO.File]::Open($jsonLock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            Assert-Throws {
                Invoke-DailyReadonlyOrchestration `
                    -RepoRoot $repoRoot `
                    -Tasks @('settings') `
                    -JsonSummary `
                    -BatchLockPath $jsonLock `
                    -AdbCommand $mockAdb `
                    -DispatchScriptPath $mockDispatch `
                    -BootstrapScriptPath $mockBootstrap `
                    -LedgerPath $ledgerFile `
                    -SummaryDir $summaryLockJson
            } '已有另一个日常只读编排批次正在运行'
            Assert-True (-not (Test-Path -LiteralPath $summaryLockJson)) '锁冲突不得写出任何 md/json 简报'
        }
        finally {
            $lockHolder.Dispose()
        }
    }

    Test-Case 'single_session_morning_runs_one_dispatch_conserves_totals_and_no_double_counting' {
        Reset-MockState -Scenario 'single_session_morning_ok' -BootCold $true -InitialSvcState 'absent'
        $ssDir = Join-Path $scratch 'summary-single-morning'
        $runSs = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Suite 'morning' `
            -SessionMode 'single-session' `
            -JsonSummary `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $ssDir
        Assert-True $runSs.Ok 'single-session morning 应成功'
        Assert-True ($runSs.SessionMode -ceq 'single-session') 'SessionMode 应为 single-session'
        Assert-True ($runSs.GatewayLifecycle -ceq 'cold_started_and_stopped') "生命周期不符：$($runSs.GatewayLifecycle)"

        $dispatchCalls = @(Read-JsonlLog $dispatchLog)
        Assert-True ($dispatchCalls.Count -eq 1) "single-session 必须只调用 1 次 dispatch.ps1，实际 $($dispatchCalls.Count)"
        Assert-True ($dispatchCalls[0].slug -match '^m3-daily-batch-morning-\d{8}-\d{6}$') "批 slug 格式不符：$($dispatchCalls[0].slug)"
        $capturedTask = Get-Content -LiteralPath $dispatchCalls[0].captured_copy -Raw -Encoding utf8
        Assert-True ($capturedTask.Contains('settings_state_readonly_check') -and $capturedTask.Contains('calendar_readonly_prepare') -and $capturedTask.Contains('press_key(key="home")')) '聚合任务卡缺少子任务指令或回桌面指引'

        $ssParsed = Get-Content -LiteralPath $runSs.JsonSummaryPath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 8
        Assert-True ($ssParsed.schema_version -eq 1 -and $ssParsed.session_mode -ceq 'single-session') 'JSON schema_version 或 session_mode 不符'
        Assert-True ($ssParsed.totals.planned -eq 4 -and $ssParsed.totals.executed -eq 4 -and $ssParsed.totals.success -eq 4 -and $ssParsed.totals.fail -eq 0) 'single-session totals 计数不符'
        Assert-True ($ssParsed.totals.dispatch_count -eq 1) "dispatch_count 应为 1，实际 $($ssParsed.totals.dispatch_count)"
        Assert-True ($ssParsed.totals.total_in_tok -eq 68000 -and $ssParsed.totals.total_cache_read -eq 48000 -and $ssParsed.totals.total_uncached_in_tok -eq 20000 -and $ssParsed.totals.total_out_tok -eq 380 -and $ssParsed.totals.total_dur_s -eq 31) 'single-session 不得将单次 token 乘以 N 倍'

        $expectedItemKeys = @('index', 'key', 'name', 'slug', 'result', 'fail_reason', 'dur_s', 'turns', 'in_tok', 'out_tok', 'cache_read', 'returned_home', 'exit_code', 'note')
        foreach ($it in $ssParsed.items) {
            $propNames = @($it.PSObject.Properties.Name)
            Assert-True ($null -eq $it.PSObject.Properties['observation']) 'single-session JSON item 不得含 observation'
            Assert-True ($null -eq $it.PSObject.Properties['trace_file']) 'single-session JSON item 不得含 trace_file'
            foreach ($reqProp in $expectedItemKeys) {
                Assert-True ($reqProp -in $propNames) "single-session JSON item 缺少键：$reqProp"
            }
            Assert-True ($null -eq $it.in_tok -and $null -eq $it.dur_s) 'single-session 子项 token/dur_s 应为 null，由批次 totals 承载'
        }
    }

    Test-Case 'single_session_safety_terminal_short_circuits_and_missing_item_fails_closed' {
        # 超过 6 项（builtin）与 filemanager 后切 UI App 均应在入锁前拒绝
        Assert-Throws {
            Invoke-DailyReadonlyOrchestration `
                -RepoRoot $repoRoot `
                -Suite 'builtin' `
                -SessionMode 'single-session' `
                -AdbCommand $mockAdb `
                -DispatchScriptPath $mockDispatch `
                -BootstrapScriptPath $mockBootstrap `
                -LedgerPath $ledgerFile `
                -SummaryDir (Join-Path $scratch 'summary-ss-too-many')
        } '最多支持 6 项'
        Assert-Throws {
            Invoke-DailyReadonlyOrchestration `
                -RepoRoot $repoRoot `
                -Tasks @('filemanager', 'notes') `
                -SessionMode 'single-session' `
                -AdbCommand $mockAdb `
                -DispatchScriptPath $mockDispatch `
                -BootstrapScriptPath $mockBootstrap `
                -LedgerPath $ledgerFile `
                -SummaryDir (Join-Path $scratch 'summary-ss-fm')
        } 'filemanager'

        # 安全终态应中止整批并把未报告的后续子项标为 skipped
        Reset-MockState -Scenario 'single_session_safety_short_circuit'
        $ssScDir = Join-Path $scratch 'summary-ss-sc'
        $runSc = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Suite 'morning' `
            -SessionMode 'single-session' `
            -JsonSummary `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $ssScDir
        Assert-True (-not $runSc.Ok) '安全终态后 Ok 必须为 false'
        Assert-True ($runSc.ShortCircuitReason -ceq 'safety-short-circuit:batch(safety-denied)') "ShortCircuitReason 不符：$($runSc.ShortCircuitReason)"
        Assert-True ($runSc.Results[0].Result -ceq 'success' -and $runSc.Results[1].Result -ceq 'fail' -and $runSc.Results[1].FailReason -ceq 'safety-denied') '前两项结果不符'
        Assert-True ($runSc.Results[2].Result -ceq 'skipped' -and $runSc.Results[3].Result -ceq 'skipped') '安全终态后未执行子项必须标为 skipped'

        # 缺失某子项 [ITEM] 报告时必须 fail-closed
        Reset-MockState -Scenario 'single_session_missing_item_report'
        $ssMissDir = Join-Path $scratch 'summary-ss-miss'
        $runMiss = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Suite 'morning' `
            -SessionMode 'single-session' `
            -JsonSummary `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $ssMissDir
        Assert-True (-not $runMiss.Ok) '缺项报告必须 fail-closed 返回 Ok=false'
        Assert-True ($runMiss.Results[2].Key -ceq 'calendar' -and $runMiss.Results[2].Result -ceq 'fail' -and $runMiss.Results[2].FailReason -ceq 'missing-item-report') '缺项子项应标 fail/missing-item-report'

        # 安全终态触发但模型幻觉全部报 success 时，必须强制覆写末尾非 skipped 项为 fail
        $contradictItems = @(
            [pscustomobject]@{ Key = 'settings'; Name = '系统状态' },
            [pscustomobject]@{ Key = 'weather'; Name = '天气' }
        )
        $contradictLines = @(
            '[ITEM settings | status=success | reason=none] ok',
            '[ITEM weather | status=success | reason=none] ok'
        )
        $contradictRes = Parse-DailySingleSessionItemReports `
            -DispatchLines $contradictLines `
            -Items $contradictItems `
            -DispatchResult 'fail' `
            -DispatchFailReason 'safety-denied' `
            -HardStopReason 'safety-denied' `
            -FailFast $false `
            -BatchSlug 'm3-daily-batch-test'
        Assert-True ($contradictRes[0].Result -ceq 'success' -and $contradictRes[1].Result -ceq 'fail' -and $contradictRes[1].FailReason -ceq 'safety-denied') '安全终态与子项全 success 矛盾时必须强制覆写为 fail'

        # 未知 key 或重复越界 [ITEM] 行时必须 fail-closed
        $protoLines = @(
            '[ITEM settings | status=success | reason=none] ok',
            '[ITEM weather | status=success | reason=none] ok',
            '[ITEM rogue | status=success | reason=none] extra'
        )
        $protoRes = Parse-DailySingleSessionItemReports `
            -DispatchLines $protoLines `
            -Items $contradictItems `
            -DispatchResult 'success' `
            -FailFast $false `
            -BatchSlug 'm3-daily-batch-test'
        Assert-True ($protoRes[0].Result -ceq 'fail' -and $protoRes[0].FailReason -ceq 'invalid-item-report') '未知或越界 [ITEM] 行必须按 invalid-item-report fail-closed'
    }

    Test-Case 'single_session_dry_run_skips_lock_bootstrap_and_summary' {
        Reset-MockState -Scenario 'single_session_morning_ok' -BootCold $true
        $dryLockSs = Join-Path $scratch 'dryrun-ss.lock'
        $ssDryDir = Join-Path $scratch 'summary-ss-dryrun'
        $runDrySs = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Suite 'morning' `
            -SessionMode 'single-session' `
            -DryRun `
            -JsonSummary `
            -BatchLockPath $dryLockSs `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $ssDryDir
        Assert-True $runDrySs.Ok 'single-session DryRun 应成功'
        Assert-True ($runDrySs.SessionMode -ceq 'single-session') 'DryRun SessionMode 应为 single-session'
        Assert-True (-not (Test-Path -LiteralPath $dryLockSs)) 'DryRun 不得建锁'
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 0) 'DryRun 不得调 bootstrap'
        Assert-True (-not (Test-Path -LiteralPath $ssDryDir)) 'DryRun 不得落盘简报'
        $dryCalls = @(Read-JsonlLog $dispatchLog)
        Assert-True ($dryCalls.Count -eq 1 -and $dryCalls[0].dry_run -eq $true) 'single-session DryRun 应仅调 1 次 dispatch -DryRun'
    }

    Test-Case 'suite_search_parameterizes_all_three_apps_and_supports_single_session' {
        $targetKeyword = '降噪耳机'
        $encodedTarget = [Uri]::EscapeDataString($targetKeyword)
        $encodedXhsDefault = [Uri]::EscapeDataString('东京三日游')
        $encodedTaobaoDefault = [Uri]::EscapeDataString('无线鼠标')
        $checksDir = Join-Path $repoRoot '.checks'

        # 1) per-task 模式：-Suite search -Keyword "降噪耳机" 跨三 App 替换（JSON keyword + 中文 urlencode）并在 finally 清理
        Reset-MockState -Scenario 'all_success'
        $summarySearch = Join-Path $scratch 'summary-search-pertask'
        $runSearch = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Suite 'search' `
            -Keyword $targetKeyword `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summarySearch
        Assert-True $runSearch.Ok 'search 套餐 per-task 应成功'
        $dispatches = @(Read-JsonlLog $dispatchLog)
        Assert-True ($dispatches.Count -eq 3) "search 套餐应派单 3 次，实际 $($dispatches.Count)"
        Assert-True ($dispatches[0].slug -match '^m3-daily-xhs-') '第 1 项应为 xhs'
        Assert-True ($dispatches[1].slug -match '^m3-daily-bili-search-') '第 2 项应为 bili-search'
        Assert-True ($dispatches[2].slug -match '^m3-daily-taobao-search-') '第 3 项应为 taobao-search'

        foreach ($call in $dispatches) {
            Assert-True ($call.task_file -match '\.checks[\\/]daily-task-[0-9a-f]+-(?:xhs|bili-search|taobao-search)\.md$') "search 项应使用 .checks 临时卡，实际：$($call.task_file)"
            Assert-True (-not (Test-Path -LiteralPath $call.task_file)) "临时任务卡必须在 finally 清理：$($call.task_file)"
        }

        $capturedXhs = Get-Content -LiteralPath $dispatches[0].captured_copy -Raw -Encoding utf8
        Assert-True ($capturedXhs.Contains('xhs_search_prepare', [StringComparison]::Ordinal)) 'xhs 临时卡应保留 xhs_search_prepare'
        Assert-True ($capturedXhs.Contains('"keyword": "降噪耳机"', [StringComparison]::Ordinal)) 'xhs 临时卡应替换 JSON keyword'
        Assert-True ($capturedXhs.Contains("xhsdiscover://search/result?keyword=$encodedTarget", [StringComparison]::Ordinal)) 'xhs 临时卡应替换中文 urlencode 深链'
        Assert-True (-not $capturedXhs.Contains('东京三日游', [StringComparison]::Ordinal) -and -not $capturedXhs.Contains($encodedXhsDefault, [StringComparison]::Ordinal)) 'xhs 临时卡不得残留默认关键词或编码'

        $capturedBili = Get-Content -LiteralPath $dispatches[1].captured_copy -Raw -Encoding utf8
        Assert-True ($capturedBili.Contains('bili_search_prepare', [StringComparison]::Ordinal)) 'bili-search 临时卡应保留 bili_search_prepare'
        Assert-True ($capturedBili.Contains('"keyword": "降噪耳机"', [StringComparison]::Ordinal)) 'bili-search 临时卡应替换 JSON keyword'
        Assert-True ($capturedBili.Contains('type_text(text="降噪耳机", mode="replace")', [StringComparison]::Ordinal)) 'bili-search 兜底站内搜索指引应替换关键词'
        Assert-True (-not $capturedBili.Contains('东京三日游', [StringComparison]::Ordinal)) 'bili-search 临时卡不得残留默认关键词'

        $capturedTaobao = Get-Content -LiteralPath $dispatches[2].captured_copy -Raw -Encoding utf8
        Assert-True ($capturedTaobao.Contains('taobao_search_prepare', [StringComparison]::Ordinal)) 'taobao-search 临时卡应保留 taobao_search_prepare'
        Assert-True ($capturedTaobao.Contains('"keyword": "降噪耳机"', [StringComparison]::Ordinal)) 'taobao-search 临时卡应替换 JSON keyword'
        Assert-True ($capturedTaobao.Contains("taobao://s.taobao.com?q=$encodedTarget", [StringComparison]::Ordinal)) 'taobao-search 临时卡应替换中文 urlencode 候选深链'
        Assert-True (-not $capturedTaobao.Contains('无线鼠标', [StringComparison]::Ordinal) -and -not $capturedTaobao.Contains($encodedTaobaoDefault, [StringComparison]::Ordinal)) 'taobao-search 临时卡不得残留默认关键词或编码'

        # 批次预热 1 次 + xhs->bili-search 1 次 + bili-search->taobao-search 1 次 = 3 次 bootstrap
        $boots = @(Read-JsonlLog $bootstrapLog)
        Assert-True ($boots.Count -eq 3) "search 跨三端应调用 3 次 bootstrap，实际 $($boots.Count)"

        # 2) single-session 模式：-Suite search -Keyword "降噪耳机" -SessionMode single-session
        Reset-MockState -Scenario 'single_session_search_ok' -BootCold $true -InitialSvcState 'absent'
        $summarySearchSs = Join-Path $scratch 'summary-search-ss'
        $runSearchSs = Invoke-DailyReadonlyOrchestration `
            -RepoRoot $repoRoot `
            -Suite 'search' `
            -Keyword $targetKeyword `
            -SessionMode 'single-session' `
            -JsonSummary `
            -AdbCommand $mockAdb `
            -DispatchScriptPath $mockDispatch `
            -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile `
            -SummaryDir $summarySearchSs
        Assert-True $runSearchSs.Ok 'search single-session 应成功'
        Assert-True ($runSearchSs.SessionMode -ceq 'single-session') 'SessionMode 应为 single-session'
        Assert-True ($runSearchSs.GatewayLifecycle -ceq 'cold_started_and_stopped') "生命周期不符：$($runSearchSs.GatewayLifecycle)"

        $ssCalls = @(Read-JsonlLog $dispatchLog)
        Assert-True ($ssCalls.Count -eq 1) "search single-session 只应派单 1 次，实际 $($ssCalls.Count)"
        Assert-True ($ssCalls[0].slug -match '^m3-daily-batch-search-\d{8}-\d{6}$') "批 slug 不符：$($ssCalls[0].slug)"
        $capturedSs = Get-Content -LiteralPath $ssCalls[0].captured_copy -Raw -Encoding utf8
        Assert-True ($capturedSs.Contains('xhs_search_prepare', [StringComparison]::Ordinal) -and $capturedSs.Contains('bili_search_prepare', [StringComparison]::Ordinal) -and $capturedSs.Contains('taobao_search_prepare', [StringComparison]::Ordinal)) '单会话搜索聚合卡应包含全部三枚搜索宏'
        Assert-True ($capturedSs.Contains("xhsdiscover://search/result?keyword=$encodedTarget", [StringComparison]::Ordinal) -and $capturedSs.Contains("taobao://s.taobao.com?q=$encodedTarget", [StringComparison]::Ordinal)) '单会话搜索聚合卡应完成双端中文 urlencode 替换'
        Assert-True (-not $capturedSs.Contains('东京三日游', [StringComparison]::Ordinal) -and -not $capturedSs.Contains('无线鼠标', [StringComparison]::Ordinal)) '单会话搜索聚合卡不得残留默认关键词'
        Assert-True ($capturedSs.Contains('press_key(key="home")', [StringComparison]::Ordinal)) '单会话跨三 UI App 应包含回桌面指引'

        $ssJson = Get-Content -LiteralPath $runSearchSs.JsonSummaryPath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 8
        Assert-True ($ssJson.totals.planned -eq 3 -and $ssJson.totals.executed -eq 3 -and $ssJson.totals.success -eq 3 -and $ssJson.totals.fail -eq 0 -and $ssJson.totals.dispatch_count -eq 1) 'search single-session totals 不符'
        Assert-True ((@($ssJson.items | ForEach-Object { [string]$_.key }) -join ',') -ceq 'xhs,bili-search,taobao-search') 'search single-session items 键序不符'

        # 3) 真实 CLI + 真实 dispatch -DryRun 集成校验 -Suite search -Keyword -SessionMode single-session
        Reset-MockState
        $summarySearchDry = Join-Path $scratch 'summary-search-dryrun'
        $drySearchOut = & $pwshPath -NoProfile -File $scriptPath `
            -Suite 'search' `
            -Keyword $targetKeyword `
            -SessionMode 'single-session' `
            -DryRun `
            -BootstrapScriptPath $mockBootstrap `
            -SummaryDir $summarySearchDry 2>&1
        Assert-True ($LASTEXITCODE -eq 0) "search single-session 真实 dispatch -DryRun 失败（exit=$LASTEXITCODE）：$($drySearchOut | Out-String)"
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 0) 'DryRun 不得调用 bootstrap'
        Assert-True (-not (Test-Path -LiteralPath $summarySearchDry)) 'DryRun 不得写出简报目录'
        $leftoverSearch = @(Get-ChildItem -LiteralPath $checksDir -Filter 'daily-*.md' -ErrorAction SilentlyContinue)
        Assert-True ($leftoverSearch.Count -eq 0) 'search 编排后 .checks 不得残留 daily-*.md 临时文件'
    }

    Test-Case 'serial_and_local_port_validation_multi_device_fail_fast_and_passthrough' {
        # 1) 显式空 -Serial 与越界 -LocalPort 拒绝且无副作用
        Reset-MockState
        Assert-Throws {
            Invoke-DailyReadonlyOrchestration -RepoRoot $repoRoot -Tasks @('settings') -Serial '' -DryRun `
                -AdbCommand $mockAdb -DispatchScriptPath $mockDispatch -BootstrapScriptPath $mockBootstrap `
                -LedgerPath $ledgerFile -SummaryDir (Join-Path $scratch 'summary-9c-bad-serial')
        } '不能为空或空白'
        Assert-Throws {
            Invoke-DailyReadonlyOrchestration -RepoRoot $repoRoot -Tasks @('settings') -LocalPort 80 -DryRun `
                -AdbCommand $mockAdb -DispatchScriptPath $mockDispatch -BootstrapScriptPath $mockBootstrap `
                -LedgerPath $ledgerFile -SummaryDir (Join-Path $scratch 'summary-9c-bad-port')
        } '1024\.\.65535'

        # 2) DryRun 保持零 adb 调用并透传 -Serial / -LocalPort
        $drySummary = Join-Path $scratch 'summary-9c-dry'
        $dryRun = Invoke-DailyReadonlyOrchestration -RepoRoot $repoRoot -Tasks @('settings') `
            -Serial '192.168.1.50:37123' -LocalPort 18848 -DryRun `
            -AdbCommand $mockAdb -DispatchScriptPath $mockDispatch -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile -SummaryDir $drySummary
        Assert-True $dryRun.Ok 'DryRun 透传 -Serial/-LocalPort 应成功'
        Assert-True (-not (Test-Path -LiteralPath $adbLog)) 'DryRun 严禁调用 adb'
        $dryDispatches = @(Read-JsonlLog $dispatchLog)
        Assert-True ($dryDispatches.Count -eq 1 -and $dryDispatches[0].serial -ceq '192.168.1.50:37123' -and $dryDispatches[0].local_port -eq 18848) 'DryRun 必须透传 -Serial 与 -LocalPort'

        # 3) 多机未传 -Serial 时立即 fail-fast（零 bootstrap/dispatch/shell 调用）
        Reset-MockState
        $env:RDR_MOCK_ADB_MULTI = '1'
        Assert-Throws {
            Invoke-DailyReadonlyOrchestration -RepoRoot $repoRoot -Tasks @('settings', 'weather') `
                -AdbCommand $mockAdb -DispatchScriptPath $mockDispatch -BootstrapScriptPath $mockBootstrap `
                -LedgerPath $ledgerFile -SummaryDir (Join-Path $scratch 'summary-9c-multi')
        } '显式传入 -Serial'
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 0) '多机 fail-fast 前不得调用 bootstrap'
        Assert-True (@(Read-JsonlLog $dispatchLog).Count -eq 0) '多机 fail-fast 前不得调用 dispatch'
        $multiAdbLines = @(Get-Content -LiteralPath $adbLog -Encoding ascii)
        Assert-True ($multiAdbLines.Count -eq 1 -and $multiAdbLines[0].Trim() -ceq 'devices') '多机 fail-fast 只能调用一次 adb devices'

        # 4) 显式无线 -Serial + -LocalPort 18848 在冷启批次下全程透传给 bootstrap/dispatch/stopservice
        Reset-MockState -Scenario 'all_success' -BootCold $true -InitialSvcState 'absent'
        $env:RDR_MOCK_ADB_MULTI = '1'
        $summary9c = Join-Path $scratch 'summary-9c-wireless'
        $run9c = Invoke-DailyReadonlyOrchestration -RepoRoot $repoRoot -Tasks @('weather', 'calendar') `
            -Serial '192.168.1.50:37123' -LocalPort 18848 `
            -AdbCommand $mockAdb -DispatchScriptPath $mockDispatch -BootstrapScriptPath $mockBootstrap `
            -LedgerPath $ledgerFile -SummaryDir $summary9c
        Assert-True ($run9c.Ok -and $run9c.GatewayLifecycle -ceq 'cold_started_and_stopped') "无线批次生命周期异常：$($run9c.GatewayLifecycle)"
        foreach ($bootCall in @(Read-JsonlLog $bootstrapLog)) {
            Assert-True ($bootCall.serial -ceq '192.168.1.50:37123') "bootstrap 必须收到 -Serial 192.168.1.50:37123，实际：$($bootCall.serial)"
        }
        foreach ($dispCall in @(Read-JsonlLog $dispatchLog)) {
            Assert-True ($dispCall.serial -ceq '192.168.1.50:37123' -and $dispCall.local_port -eq 18848) 'dispatch 必须收到 -Serial 与 -LocalPort 18848'
        }
        $adb9cLines = @(Get-Content -LiteralPath $adbLog -Encoding ascii)
        Assert-True (@($adb9cLines | Where-Object { $_ -match '^-s 192\.168\.1\.50:37123 .*am stopservice' }).Count -eq 1) 'Stop-DailyBatchOwnedGatewayService 必须带 -s 192.168.1.50:37123'
    }

    Write-Host "run daily readonly offline: $passed passed, 0 failed"
}
finally {
    foreach ($key in $savedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($key, $savedEnv[$key], 'Process')
    }
    if (Test-Path -LiteralPath $scratch) {
        Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
}
