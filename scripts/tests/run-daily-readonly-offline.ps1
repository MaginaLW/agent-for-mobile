#Requires -Version 7.5
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)
. (Join-Path $PSScriptRoot 'test-helpers.ps1')

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$scriptPath = Join-Path $repoRoot 'scripts\run-daily-readonly.ps1'
$pwshPath = (Get-Process -Id $PID).Path
. $scriptPath

$scratch = New-TestScratchDir (Join-Path $repoRoot '.checks') 'run-daily-readonly-offline'
$savedEnv = Save-TestEnv @('RDR_MOCK_LEDGER','RDR_MOCK_DISPATCH_LOG','RDR_MOCK_BOOTSTRAP_LOG','RDR_MOCK_SCENARIO','RDR_MOCK_BOOT_FAIL','RDR_MOCK_BOOT_COLD','RDR_MOCK_BOOT_MALFORMED','RDR_MOCK_ADB_LOG','RDR_MOCK_ADB_STATE','RDR_MOCK_CAPTURE_DIR','RDR_MOCK_ADB_MULTI','RDR_MOCK_RO_SERIALNO')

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

    Set-Content -LiteralPath $mockAdb -Encoding ascii -Value @'
@echo off
setlocal EnableExtensions EnableDelayedExpansion
>>"%RDR_MOCK_ADB_LOG%" echo %*
if /I "%~1"=="devices" (
  echo List of devices attached
  if "%RDR_MOCK_ADB_MULTI%"=="1" (
    echo FAKE-DAILY-01	device
    echo FAKE-DAILY-02	device
    exit /b 0
  )
  echo FAKE-DAILY-01	device
  exit /b 0
)
if "%~1"=="-s" (
  if "%~2"=="" exit /b 9
  shift
  shift
)
if "%~1"=="get-state" (echo device& exit /b 0)
if "%~1"=="get-serialno" (echo FAKE-DAILY-01& exit /b 0)
if "%~1"=="shell" (
  if "%~2"=="getprop" if "%~3"=="ro.serialno" (
    if "%RDR_MOCK_RO_SERIALNO%"=="" (echo PA2553-HW-DAILY) else (echo %RDR_MOCK_RO_SERIALNO%)
    exit /b 0
  )
  if "%~2"=="run-as" if "%~3"=="dev.magina.gateway" if "%~4"=="am" if "%~5"=="stopservice" (
    if not "%RDR_MOCK_ADB_STATE%"=="" >"%RDR_MOCK_ADB_STATE%" echo absent
    echo Service stopped
    exit /b 255
  )
  if "%~2"=="dumpsys" if "%~3"=="activity" if "%~4"=="services" (
    set "CUR_SVC=absent"
    if not "%RDR_MOCK_ADB_STATE%"=="" if exist "%RDR_MOCK_ADB_STATE%" set /p CUR_SVC=<"%RDR_MOCK_ADB_STATE%"
    if /I "!CUR_SVC!"=="foreground" (
      echo   * ServiceRecord{1234 u0 dev.magina.gateway/.GatewayService}
      echo     isForeground=true foregroundId=1
      exit /b 0
    )
    echo ^(nothing^)
    exit /b 0
  )
)
echo unsupported adb: %* 1>&2& exit /b 9
'@

    Set-Content -LiteralPath $mockDispatch -Encoding utf8 -Value @'
param([string]$TaskFile,[string]$Slug,[int]$TimeoutMin=15,[string]$Model='',[string]$Serial='',[int]$LocalPort=0,[switch]$DryRun)
$ErrorActionPreference='Stop'; Set-StrictMode -Version 3.0
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); $OutputEncoding=[Text.UTF8Encoding]::new($false)
$tc = if ($TaskFile -and (Test-Path -LiteralPath $TaskFile -PathType Leaf)) { [IO.File]::ReadAllText($TaskFile, [Text.UTF8Encoding]::new($false,$true)) } else { '' }
$cap = ''
if ($env:RDR_MOCK_CAPTURE_DIR) { $cap = Join-Path $env:RDR_MOCK_CAPTURE_DIR ("$Slug-" + [guid]::NewGuid().ToString('N') + '.md'); [IO.File]::WriteAllText($cap, $tc, [Text.UTF8Encoding]::new($false)) }
Add-Content -LiteralPath $env:RDR_MOCK_DISPATCH_LOG -Encoding utf8 -Value ([ordered]@{ slug=$Slug; task_file=$TaskFile; timeout_min=$TimeoutMin; model=$Model; serial=$Serial; local_port=$LocalPort; dry_run=[bool]$DryRun; captured_copy=$cap } | ConvertTo-Json -Compress)
if ($DryRun) { Write-Host "[DryRun] executor=gateway brain=codex slug=$Slug timeout=${TimeoutMin}min"; exit 0 }

$sc = if ($env:RDR_MOCK_SCENARIO) { $env:RDR_MOCK_SCENARIO } else { 'all_success' }
$c = @{ r='success'; fr=''; dur=15; t=1; in=40000; out=200; cr=30000; note='executor=gateway'; obs="正常只读摘要（$Slug）"; ec=0; wl=$true }
$slugRules = @{
    normal_fail_clock = @{ m='-clock-'; r='fail'; fr='verify-fail'; ec=1; note='executor=gateway | gateway-tool-failure'; obs='时钟首屏核对失败' }
    safety_denied_filemanager = @{ m='-filemanager-'; r='fail'; fr='safety-denied'; ec=1; note='executor=gateway | gateway-tool-failure'; obs='命中 E_BLOCKED 安全门拒绝' }
    perm_missing_notifications = @{ m='-notifications-'; r='fail'; fr='perm-missing'; ec=1; note='executor=gateway | gateway-tool-failure'; obs='通知读取未授权 E_PERM_MISSING' }
    perm_missing_no_ledger_fallback = @{ m='-notifications-'; wl=$false; r='fail'; ec=1; obs='工具返回 E_PERM_MISSING 缺少通知监听权限' }
    failfast_timeout_clock = @{ m='-clock-'; r='timeout'; fr='dispatch-timeout'; ec=1; dur=300; obs='任务超时终止' }
    shopping_paused_jd = @{ m='-jd-'; r='paused'; ec=0; obs='账号未登录，需要现场处理登录前置条件' }
    fail_xhs = @{ m='-xhs-'; r='fail'; fr='verify-fail'; ec=1; obs='搜索结果页校验失败' }
}
if ($slugRules.ContainsKey($sc) -and $Slug -match $slugRules[$sc].m) { foreach ($k in $slugRules[$sc].Keys) { if ($k -ne 'm') { $c[$k] = $slugRules[$sc][$k] } } }
switch ($sc) {
    'morning_sensitive' { $h=('a1b2c3d4'*4); $c.obs="城市晴 22C；Bearer secretToken998877 token=$h 路径 X:\MockUser\private\dump.txt 手机 13800138000 验证码 654321"; $c.note="executor=gateway | ref=$h" }
    'success_mentions_code' { $c.obs='未命中 E_PERM_MISSING 且未触发 E_BLOCKED，只读核对完成' }
    'single_session_morning_ok' { $c.t=4; $c.dur=31; $c.in=68000; $c.out=380; $c.cr=48000; $c.obs="单会话摘要：`n[ITEM settings | status=success | reason=none] ok`n[ITEM weather | status=success | reason=none] 晴20C`n[ITEM calendar | status=success | reason=none] 无日程`n[ITEM notifications | status=success | reason=none] 2条" }
    'single_session_safety_short_circuit' { $c.r='fail'; $c.fr='safety-denied'; $c.ec=1; $c.dur=22; $c.t=2; $c.in=45000; $c.out=190; $c.cr=25000; $c.note='executor=gateway | gateway-tool-failure'; $c.obs="命中 E_BLOCKED：`n[ITEM settings | status=success | reason=none] ok`n[ITEM weather | status=fail | reason=safety-denied] E_BLOCKED" }
    'single_session_missing_item_report' { $c.dur=25; $c.t=3; $c.in=50000; $c.out=220; $c.cr=30000; $c.obs="漏报 calendar：`n[ITEM settings | status=success | reason=none] ok`n[ITEM weather | status=success | reason=none] ok`n[ITEM notifications | status=success | reason=none] ok" }
    'single_session_search_ok' { $c.t=5; $c.dur=44; $c.in=82000; $c.out=520; $c.cr=56000; $c.obs="搜索摘要：`n[ITEM xhs | status=success | reason=none] ok`n[ITEM bili-search | status=success | reason=none] ok`n[ITEM taobao-search | status=success | reason=none] ok" }
}
$trace = "20261129-100000-$Slug-gateway-codex-leg1.jsonl"
if ($c.wl) {
    if (-not (Test-Path -LiteralPath $env:RDR_MOCK_LEDGER -PathType Leaf)) { Set-Content -LiteralPath $env:RDR_MOCK_LEDGER -Value 'time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason' -Encoding utf8 }
    Add-Content -LiteralPath $env:RDR_MOCK_LEDGER -Encoding utf8 -Value "2026-11-29T10:00:00,$Slug,1,codex,$Model,$($c.t),$($c.in),$($c.out),$($c.cr),0,,$($c.dur),$($c.r),00000000-0000-0000-0000-000000000001,$trace,$($c.note),$($c.fr)"
}
Write-Host "───── 派单结果：$($c.r)（gateway · $($c.t) 轮 · 订阅通道/无 API cost · $($c.dur)s）─────"
if ($c.r -ceq 'paused') { Write-Host "[AWAIT_CONFIRM]`n屏幕现状：登录页`n待处理前置条件：$($c.obs)`n剩余步骤：登录后继续" }
else { Write-Host "结果：$(if ($c.r -ceq 'success') { '成功' } else { '失败' })`n步数：$($c.t)`n关键观察：$($c.obs)`n新坑：无" }
if ($c.note) { Write-Host "note: $($c.note)" }; if ($c.fr) { Write-Host "fail_reason: $($c.fr)" }; Write-Host "trace: $trace"
exit $c.ec
'@

    Set-Content -LiteralPath $mockBootstrap -Encoding utf8 -Value @'
param([string]$Serial='',[switch]$ReturnHome,[switch]$Json)
$ErrorActionPreference='Stop'; Set-StrictMode -Version 3.0
Add-Content -LiteralPath $env:RDR_MOCK_BOOTSTRAP_LOG -Encoding utf8 -Value ([ordered]@{ serial=$Serial; return_home=[bool]$ReturnHome; json=[bool]$Json } | ConvertTo-Json -Compress)
if ($env:RDR_MOCK_BOOT_MALFORMED -ceq '1') { Write-Output '{"foo":1}'; exit 0 }
if ($env:RDR_MOCK_BOOT_FAIL -ceq '1') { if ($Json) { [pscustomobject]@{ Ok=$false; Status='device_unavailable'; ColdStarted=$false; ReturnedHome=$false; ServiceState='unknown'; Message='fail' } | ConvertTo-Json -Depth 4 }; exit 1 }
$cold = $false
if ($env:RDR_MOCK_BOOT_COLD -ceq '1') {
    $cur = if ($env:RDR_MOCK_ADB_STATE -and (Test-Path -LiteralPath $env:RDR_MOCK_ADB_STATE -PathType Leaf)) { ([IO.File]::ReadAllText($env:RDR_MOCK_ADB_STATE, [Text.Encoding]::ASCII)).Trim() } else { 'absent' }
    if ($cur -ine 'foreground') { $cold = $true; if ($env:RDR_MOCK_ADB_STATE) { [IO.File]::WriteAllText($env:RDR_MOCK_ADB_STATE, 'foreground', [Text.Encoding]::ASCII) } }
}
if ($Json) { [pscustomobject]@{ Ok=$true; Status=$(if ($cold) { 'cold_started' } else { 'already_running' }); ColdStarted=$cold; ReturnedHome=[bool]$ReturnHome; ServiceState='foreground'; Message='ok' } | ConvertTo-Json -Depth 4 }
exit 0
'@

    function Reset-Mock([string]$Scenario='all_success',[bool]$BootFail=$false,[bool]$BootCold=$false,[string]$Svc='absent',[bool]$BootBad=$false) {
        $env:RDR_MOCK_LEDGER=$ledgerFile; $env:RDR_MOCK_DISPATCH_LOG=$dispatchLog; $env:RDR_MOCK_BOOTSTRAP_LOG=$bootstrapLog
        $env:RDR_MOCK_SCENARIO=$Scenario; $env:RDR_MOCK_BOOT_FAIL=$(if ($BootFail) {'1'} else {'0'}); $env:RDR_MOCK_BOOT_COLD=$(if ($BootCold) {'1'} else {'0'})
        $env:RDR_MOCK_BOOT_MALFORMED=$(if ($BootBad) {'1'} else {'0'}); $env:RDR_MOCK_ADB_LOG=$adbLog; $env:RDR_MOCK_ADB_STATE=$adbStateFile
        $env:RDR_MOCK_CAPTURE_DIR=$captureDir; $env:RDR_MOCK_ADB_MULTI='0'; $env:RDR_MOCK_RO_SERIALNO=''
        Set-Content -LiteralPath $adbStateFile -Value $Svc -NoNewline -Encoding ascii
        Remove-Item -LiteralPath $ledgerFile,$dispatchLog,$bootstrapLog,$adbLog -Force -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath $captureDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    function Invoke-Daily([hashtable]$P) {
        $base = @{ RepoRoot=$repoRoot; AdbCommand=$mockAdb; DispatchScriptPath=$mockDispatch; BootstrapScriptPath=$mockBootstrap; LedgerPath=$ledgerFile; SummaryDir=(Join-Path $scratch ("sum-" + [guid]::NewGuid().ToString('N').Substring(0,8))) }
        foreach ($k in $P.Keys) { $base[$k] = $P[$k] }
        Invoke-DailyReadonlyOrchestration @base
    }

    Test-Case 'whitelist_registry_suites_and_arg_validation' {
        Reset-Mock
        Assert-Throws { Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot } '必须指定 -Suite'
        Assert-Throws { Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot -Suite 'morning' -Tasks @('weather') } '不能同时指定'
        foreach ($bad in @('m0-1-bluetooth-off','m0-2-wechat-text','m0-4-wechat-screenshot','wechat-send-text','wechat-send-screenshot','wechat-landscape-prepare','p0-safety-allow','kuaishou','快手','zhihu','weibo','../AGENTS.md','unknown-task')) {
            Assert-Throws { Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot -Tasks @($bad) } '拒绝非白名单/写操作任务'
        }
        $reg = Get-DailyReadonlyRegistry; $suites = Get-DailyReadonlySuites
        Assert-True ($reg.Count -eq 20 -and -not $reg.Contains('kuaishou') -and -not $reg.Contains('zhihu') -and -not $reg.Contains('weibo') -and $reg.Contains('douyin') -and $reg['bili-search'].SupportsKeyword -and $reg['taobao-search'].SupportsKeyword) '注册表不符'
        foreach ($k in $reg.Keys) { Assert-True ([bool]$reg[$k].Readonly) "非只读：$k" }
        Assert-True ((@($suites['social']) -join ',') -ceq 'xhs,bili,douyin' -and (@($suites['search']) -join ',') -ceq 'xhs,bili-search,taobao-search') '套餐不符'
        foreach ($sn in @('morning','social','builtin','search')) { Assert-True ((Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot -Suite $sn).Items.Count -ge 2) "套餐项数不足：$sn" }
        $sp = Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot -Suite 'shopping'; Assert-True ($sp.Items.Count -eq 1 -and $sp.Items[0].Key -ceq 'taobao') 'shopping 不符'
        $ep = Resolve-DailyReadonlyTaskPlan -RepoRoot $repoRoot -Tasks @('taobao','jd'); Assert-True ($ep.Items.Count -eq 2 -and $ep.Items[1].Key -ceq 'jd') '显式 jd 失败'
    }

    Test-Case 'morning_cli_desensitization_return_home_and_same_app_dedup' {
        Reset-Mock 'morning_sensitive'; $sd = Join-Path $scratch 'sum-morning'
        $out = (& $pwshPath -NoProfile -File $scriptPath -Suite 'morning' -AdbCommand $mockAdb -DispatchScriptPath $mockDispatch -BootstrapScriptPath $mockBootstrap -LedgerPath $ledgerFile -SummaryDir $sd 2>&1) | Out-String
        Assert-True ($LASTEXITCODE -eq 0 -and $out.Contains('日常只读编排汇总') -and @(Read-JsonlLog $dispatchLog).Count -eq 4 -and @(Read-JsonlLog $bootstrapLog).Count -eq 2) 'morning 编排异常'
        $md = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $sd -Filter 'daily-*-morning.md')[0].FullName -Raw -Encoding utf8
        foreach ($sec in @(('a1b2c3d4'*4),'secretToken998877','X:\MockUser','13800138000','654321')) { Assert-NotContains $md $sec "简报泄露：$sec" }
        foreach ($kw in @('<redacted-hex>','Bearer <redacted>','成功 **4**','未执行 **0**','borrowed_existing')) { Assert-Contains $md $kw }

        Reset-Mock; $rOff = Invoke-Daily @{ Tasks=@('filemanager','notes'); ReturnHomeBetweenTasks=$false; ManageGatewayLifecycle=$false }
        Assert-True ($rOff.Ok -and $rOff.GatewayLifecycle -ceq 'managed_per_task' -and @(Read-JsonlLog $bootstrapLog).Count -eq 0) '关回桌面失败'
        Reset-Mock; $rOn = Invoke-Daily @{ Tasks=@('filemanager','notes'); ManageGatewayLifecycle=$false }
        Assert-True ($rOn.Ok -and @(Read-JsonlLog $bootstrapLog).Count -eq 1 -and $rOn.Results[1].ReturnedHome) '开回桌面失败'
        Reset-Mock; $rSame = Invoke-Daily @{ Tasks=@('weather','weather'); ManageGatewayLifecycle=$false }
        Assert-True ($rSame.Ok -and @(Read-JsonlLog $bootstrapLog).Count -eq 0 -and $rSame.Results[0].Slug -cne $rSame.Results[1].Slug) '同 App 去重/唯一 slug 失败'
    }

    Test-Case 'keyword_parameterization_cleanup_and_suite_search_dual_mode' {
        $checksDir = Join-Path $repoRoot '.checks'
        Reset-Mock 'all_success'
        $rKw = Invoke-Daily @{ Tasks=@('xhs','bili'); Keyword='京都红叶' }
        $d = @(Read-JsonlLog $dispatchLog); $cx = Get-Content -LiteralPath $d[0].captured_copy -Raw -Encoding utf8
        Assert-True ($rKw.Ok -and $d.Count -eq 2 -and -not (Test-Path -LiteralPath $d[0].task_file) -and $cx.Contains('"keyword": "京都红叶"') -and $cx.Contains([Uri]::EscapeDataString('京都红叶')) -and -not $cx.Contains('东京三日游')) 'xhs 关键词替换异常'
        Reset-Mock 'fail_xhs'; $rKf = Invoke-Daily @{ Tasks=@('xhs','bili'); Keyword='大阪美食'; FailFast=$true }
        Assert-True (-not $rKf.Ok -and @(Read-JsonlLog $dispatchLog).Count -eq 1 -and -not (Test-Path -LiteralPath (@(Read-JsonlLog $dispatchLog)[0].task_file))) '失败短路清理失败'
        Assert-Throws { New-DailyParameterizedTaskFile -SourcePath (Join-Path $repoRoot 'scripts\tasks\m0-3-xhs-summary.md') -TempDir $checksDir -TaskKey 'xhs' -DefaultKeyword '东京三日游' -Keyword "a`nb" } '换行或控制字符'

        # -Suite search (per-task + single-session + real dispatch DryRun)
        $kw = '降噪耳机'; $enc = [Uri]::EscapeDataString($kw)
        Reset-Mock 'all_success'; $rs1 = Invoke-Daily @{ Suite='search'; Keyword=$kw }
        $ds1 = @(Read-JsonlLog $dispatchLog); Assert-True ($rs1.Ok -and $ds1.Count -eq 3 -and @(Read-JsonlLog $bootstrapLog).Count -eq 3) 'search per-task 异常'
        $c0 = Get-Content -LiteralPath $ds1[0].captured_copy -Raw; $c1 = Get-Content -LiteralPath $ds1[1].captured_copy -Raw; $c2 = Get-Content -LiteralPath $ds1[2].captured_copy -Raw
        Assert-True ($c0.Contains("xhsdiscover://search/result?keyword=$enc") -and -not $c0.Contains('东京三日游') -and $c1.Contains('bili_search_prepare') -and $c1.Contains('type_text(text="降噪耳机", mode="replace")') -and $c2.Contains("taobao://s.taobao.com?q=$enc") -and -not $c2.Contains('无线鼠标')) 'search 三端替换异常'

        Reset-Mock 'single_session_search_ok' $false $true 'absent'
        $rs2 = Invoke-Daily @{ Suite='search'; Keyword=$kw; SessionMode='single-session'; JsonSummary=$true }
        $ds2 = @(Read-JsonlLog $dispatchLog); $cs2 = Get-Content -LiteralPath $ds2[0].captured_copy -Raw
        $j2 = Get-Content -LiteralPath $rs2.JsonSummaryPath -Raw | ConvertFrom-Json -Depth 8
        Assert-True ($rs2.Ok -and $rs2.GatewayLifecycle -ceq 'cold_started_and_stopped' -and $ds2.Count -eq 1 -and $cs2.Contains('xhs_search_prepare') -and $cs2.Contains('bili_search_prepare') -and $cs2.Contains('taobao_search_prepare') -and $cs2.Contains('press_key(key="home")') -and $j2.totals.dispatch_count -eq 1 -and (@($j2.items | ForEach-Object key) -join ',') -ceq 'xhs,bili-search,taobao-search') 'search single-session 异常'

        Reset-Mock; $sdry = Join-Path $scratch 's-dry'
        $null = & $pwshPath -NoProfile -File $scriptPath -Suite 'search' -Keyword $kw -SessionMode 'single-session' -DryRun -BootstrapScriptPath $mockBootstrap -SummaryDir $sdry 2>&1
        Assert-True ($LASTEXITCODE -eq 0 -and @(Read-JsonlLog $bootstrapLog).Count -eq 0 -and -not (Test-Path -LiteralPath $sdry) -and @(Get-ChildItem -LiteralPath $checksDir -Filter 'daily-*.md' -ErrorAction SilentlyContinue).Count -eq 0) 'search DryRun 集成异常'
    }

    Test-Case 'failure_continuation_short_circuits_and_failfast_matrix' {
        Reset-Mock 'normal_fail_clock'; $r1 = Invoke-Daily @{ Tasks=@('weather','clock','calendar') }
        Assert-True (-not $r1.Ok -and @(Read-JsonlLog $dispatchLog).Count -eq 3 -and $r1.Results[1].FailReason -ceq 'verify-fail' -and $r1.Results[2].Result -ceq 'success' -and -not $r1.ShortCircuitReason) '普通失败未续跑'

        Reset-Mock 'safety_denied_filemanager'; $sSf = Join-Path $scratch 's-sf'
        $null = & $pwshPath -NoProfile -File $scriptPath -Tasks 'weather,filemanager,notes,clock' -AdbCommand $mockAdb -DispatchScriptPath $mockDispatch -BootstrapScriptPath $mockBootstrap -LedgerPath $ledgerFile -SummaryDir $sSf 2>&1
        $mdSf = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $sSf -Filter 'daily-*.md')[0].FullName -Raw
        Assert-True ($LASTEXITCODE -eq 1 -and @(Read-JsonlLog $dispatchLog).Count -eq 2 -and $mdSf.Contains('safety-short-circuit:filemanager(safety-denied)')) 'safety-denied 短路失败'

        foreach ($sc in @('perm_missing_notifications','perm_missing_no_ledger_fallback')) {
            Reset-Mock $sc; $rp = Invoke-Daily @{ Tasks=@('notifications','weather','calendar') }
            Assert-True (-not $rp.Ok -and @(Read-JsonlLog $dispatchLog).Count -eq 1 -and $rp.Results[1].Result -ceq 'skipped' -and $rp.Results[1].FailReason -ceq 'short-circuited-by-perm-missing') "perm-missing 短路失败：$sc"
        }

        Reset-Mock 'failfast_timeout_clock'; $rf = Invoke-Daily @{ Tasks=@('weather','clock','calendar'); FailFast=$true }
        Assert-True (-not $rf.Ok -and @(Read-JsonlLog $dispatchLog).Count -eq 2 -and $rf.Results[2].FailReason -ceq 'fail-fast-skipped') 'FailFast timeout 失败'
        Reset-Mock 'shopping_paused_jd'; $rsh = Invoke-Daily @{ Tasks=@('taobao','jd'); FailFast=$true }
        Assert-True ($rsh.Ok -and $rsh.Results[1].Result -ceq 'paused') 'paused 不应触发 FailFast'
        Reset-Mock 'success_mentions_code'; $rnf = Invoke-Daily @{ Tasks=@('settings','weather') }
        Assert-True ($rnf.Ok -and @(Read-JsonlLog $dispatchLog).Count -eq 2) '成功提及错误码误短路'
        Reset-Mock 'all_success' $true; $rbf = Invoke-Daily @{ Tasks=@('weather','clock','calendar'); ManageGatewayLifecycle=$false; FailFast=$true } 3>$null
        Assert-True (-not $rbf.Ok -and @(Read-JsonlLog $dispatchLog).Count -eq 1 -and $rbf.Results[1].FailReason -ceq 'bootstrap-failed') '任务间 bootstrap 失败 FailFast 异常'
    }

    Test-Case 'gateway_lifecycle_lock_prewarm_malformed_dryrun_and_json_summary' {
        # 冷启拥有+停服(255) / 热借用不停服 / 中途安全短路仍停服
        Reset-Mock 'all_success' $false $true 'absent'; $rc = Invoke-Daily @{ Tasks=@('weather','calendar') }
        Assert-True ($rc.Ok -and $rc.GatewayLifecycle -ceq 'cold_started_and_stopped' -and @(Get-Content -LiteralPath $adbLog | Where-Object { $_ -match 'am stopservice' }).Count -eq 1) '冷启停服失败'
        Reset-Mock 'all_success' $false $false 'foreground'; $rh = Invoke-Daily @{ Tasks=@('weather','calendar') }
        Assert-True ($rh.Ok -and $rh.GatewayLifecycle -ceq 'borrowed_existing' -and @(if (Test-Path -LiteralPath $adbLog) { Get-Content -LiteralPath $adbLog | Where-Object { $_ -match 'stopservice' } }).Count -eq 0) '热借用误停服'
        Reset-Mock 'safety_denied_filemanager' $false $true 'absent'; $rm = Invoke-Daily @{ Tasks=@('weather','filemanager','notes') }
        Assert-True (-not $rm.Ok -and $rm.GatewayLifecycle -ceq 'cold_started_and_stopped' -and @(Get-Content -LiteralPath $adbLog | Where-Object { $_ -match 'am stopservice' }).Count -eq 1) '中途短路未停服'

        # 预热失败 / 畸形 JSON 预热
        Reset-Mock 'all_success' $true; $rpf = Invoke-Daily @{ Tasks=@('settings','weather','calendar'); JsonSummary=$true }
        $jpf = Get-Content -LiteralPath $rpf.JsonSummaryPath -Raw | ConvertFrom-Json -Depth 8
        Assert-True (-not $rpf.Ok -and $rpf.GatewayLifecycle -ceq 'bootstrap_failed' -and @(Read-JsonlLog $dispatchLog).Count -eq 0 -and $jpf.totals.not_executed -eq 3 -and $jpf.totals.fail -eq 0) '预热失败统计异常'
        Reset-Mock 'all_success' $false $false 'absent' $true; $rmf = Invoke-Daily @{ Tasks=@('settings','weather') }
        Assert-True (-not $rmf.Ok -and $rmf.ShortCircuitReason -ceq 'batch-bootstrap-failed:invalid-bootstrap-json' -and @(Read-JsonlLog $dispatchLog).Count -eq 0) '畸形 bootstrap JSON 异常'

        # 批锁互斥与释放
        $lk = Join-Path $scratch 'b.lock'; $sLk = Join-Path $scratch 's-lk'
        $h = [IO.File]::Open($lk, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try { Reset-Mock; Assert-Throws { Invoke-Daily @{ Tasks=@('settings'); BatchLockPath=$lk; JsonSummary=$true; SummaryDir=$sLk } } '已有另一个日常只读编排批次正在运行'; Assert-True (-not (Test-Path -LiteralPath $sLk) -and @(Read-JsonlLog $bootstrapLog).Count -eq 0) '锁冲突有副作用' } finally { $h.Dispose() }
        Reset-Mock; $ral = Invoke-Daily @{ Tasks=@('settings'); BatchLockPath=$lk }
        Assert-True ($ral.Ok -and (Test-Path -LiteralPath $lk -PathType Leaf)) '锁释放后执行失败'
        $re = [IO.File]::Open($lk, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None); $re.Dispose()

        # JsonSummary UTF-8 无 BOM + 脱敏 + totals 守恒 + DryRun 零落盘
        Reset-Mock 'morning_sensitive' $false $true 'absent'; $sj = Join-Path $scratch 's-json'
        $co = (& $pwshPath -NoProfile -File $scriptPath -Suite 'morning' -JsonSummary -AdbCommand $mockAdb -DispatchScriptPath $mockDispatch -BootstrapScriptPath $mockBootstrap -LedgerPath $ledgerFile -SummaryDir $sj 2>&1) | Out-String
        Assert-True ($LASTEXITCODE -eq 0 -and $co.Contains('JSON 简报已写入：')) 'JsonSummary CLI 失败'
        $jf = (Get-ChildItem -LiteralPath $sj -Filter 'daily-*-morning.json')[0].FullName
        $rawB = [IO.File]::ReadAllBytes($jf); Assert-True (-not ($rawB[0] -eq 0xEF -and $rawB[1] -eq 0xBB -and $rawB[2] -eq 0xBF)) 'JSON 含 BOM'
        $jTxt = [Text.UTF8Encoding]::new($false,$true).GetString($rawB)
        foreach ($sec in @(('a1b2c3d4'*4),'secretToken998877','X:\MockUser','13800138000','654321')) { Assert-NotContains $jTxt $sec }
        $jp = $jTxt | ConvertFrom-Json -Depth 8
        Assert-True ($jp.schema_version -eq 1 -and $jp.ok -and $jp.totals.planned -eq 4 -and $jp.totals.total_in_tok -eq 160000 -and $jp.items.Count -eq 4 -and $null -eq $jp.items[0].PSObject.Properties['observation'] -and $null -eq $jp.items[0].PSObject.Properties['trace_file']) 'JSON 结构异常'

        Reset-Mock 'all_success' $false $true; $dlk = Join-Path $scratch 'dry.lock'; $sdry = Join-Path $scratch 's-dry2'
        $rd = Invoke-Daily @{ Tasks=@('settings','weather'); DryRun=$true; JsonSummary=$true; BatchLockPath=$dlk; SummaryDir=$sdry }
        Assert-True ($rd.Ok -and $rd.GatewayLifecycle -ceq 'dry_run' -and -not (Test-Path -LiteralPath $dlk) -and -not (Test-Path -LiteralPath $sdry) -and $rd.JsonSummaryPath -ceq '') 'DryRun 有副作用'
    }

    Test-Case 'single_session_and_9c_serial_local_port' {
        Assert-Throws { Invoke-Daily @{ Suite='builtin'; SessionMode='single-session' } } '最多支持 6 项'
        Assert-Throws { Invoke-Daily @{ Tasks=@('filemanager','notes'); SessionMode='single-session' } } 'filemanager'

        Reset-Mock 'single_session_morning_ok' $false $true 'absent'
        $rss = Invoke-Daily @{ Suite='morning'; SessionMode='single-session'; JsonSummary=$true }
        $j = Get-Content -LiteralPath $rss.JsonSummaryPath -Raw | ConvertFrom-Json -Depth 8
        Assert-True ($rss.Ok -and @(Read-JsonlLog $dispatchLog).Count -eq 1 -and $j.session_mode -ceq 'single-session' -and $j.totals.dispatch_count -eq 1 -and $j.totals.total_in_tok -eq 68000 -and $j.totals.total_uncached_in_tok -eq 20000 -and $null -eq $j.items[0].in_tok) 'single-session morning 异常'

        Reset-Mock 'single_session_safety_short_circuit'
        $rsc = Invoke-Daily @{ Suite='morning'; SessionMode='single-session'; JsonSummary=$true }
        Assert-True (-not $rsc.Ok -and $rsc.ShortCircuitReason -ceq 'safety-short-circuit:batch(safety-denied)' -and $rsc.Results[1].Result -ceq 'fail' -and $rsc.Results[2].Result -ceq 'skipped' -and $rsc.Results[3].Result -ceq 'skipped') 'single-session 安全短路异常'

        Reset-Mock 'single_session_missing_item_report'
        $rmis = Invoke-Daily @{ Suite='morning'; SessionMode='single-session'; JsonSummary=$true }
        Assert-True (-not $rmis.Ok -and $rmis.Results[2].FailReason -ceq 'missing-item-report') '缺项未 fail-closed'

        $ci = @([pscustomobject]@{Key='settings';Name='s'},[pscustomobject]@{Key='weather';Name='w'})
        $rOvr = Parse-DailySingleSessionItemReports -DispatchLines @('[ITEM settings | status=success | reason=none] ok','[ITEM weather | status=success | reason=none] ok') -Items $ci -DispatchResult 'fail' -DispatchFailReason 'safety-denied' -HardStopReason 'safety-denied' -FailFast $false -BatchSlug 'b'
        Assert-True ($rOvr[1].Result -ceq 'fail' -and $rOvr[1].FailReason -ceq 'safety-denied') '安全终态覆盖失败'
        $rInv = Parse-DailySingleSessionItemReports -DispatchLines @('[ITEM settings | status=success | reason=none] ok','[ITEM weather | status=success | reason=none] ok','[ITEM rogue | status=success | reason=none] x') -Items $ci -DispatchResult 'success' -FailFast $false -BatchSlug 'b'
        Assert-True ($rInv[0].Result -ceq 'fail' -and $rInv[0].FailReason -ceq 'invalid-item-report') '未知 key 未 fail-closed'

        # 9C Serial / LocalPort 校验、多机 fail-fast 与全程透传
        Reset-Mock
        Assert-Throws { Invoke-Daily @{ Tasks=@('settings'); Serial=''; DryRun=$true } } '不能为空或空白'
        Assert-Throws { Invoke-Daily @{ Tasks=@('settings'); LocalPort=80; DryRun=$true } } '1024\.\.65535'
        $r9d = Invoke-Daily @{ Tasks=@('settings'); Serial='192.168.1.50:37123'; LocalPort=18848; DryRun=$true }
        $d9 = @(Read-JsonlLog $dispatchLog); Assert-True ($r9d.Ok -and -not (Test-Path -LiteralPath $adbLog) -and $d9[0].serial -ceq '192.168.1.50:37123' -and $d9[0].local_port -eq 18848) 'DryRun 9C 失败'
        Reset-Mock; $env:RDR_MOCK_ADB_MULTI = '1'
        Assert-Throws { Invoke-Daily @{ Tasks=@('settings','weather') } } '显式传入 -Serial'
        Assert-True (@(Read-JsonlLog $bootstrapLog).Count -eq 0 -and @(Get-Content -LiteralPath $adbLog).Count -eq 1) '多机 fail-fast 失败'
        Reset-Mock 'all_success' $false $true 'absent'; $env:RDR_MOCK_ADB_MULTI = '1'
        $r9w = Invoke-Daily @{ Tasks=@('weather','calendar'); Serial='192.168.1.50:37123'; LocalPort=18848 }
        Assert-True ($r9w.Ok -and $r9w.GatewayLifecycle -ceq 'cold_started_and_stopped' -and @((Read-JsonlLog $bootstrapLog) | Where-Object { $_.serial -cne '192.168.1.50:37123' }).Count -eq 0 -and @((Read-JsonlLog $dispatchLog) | Where-Object { $_.serial -cne '192.168.1.50:37123' -or $_.local_port -ne 18848 }).Count -eq 0 -and @(Get-Content -LiteralPath $adbLog | Where-Object { $_ -match '^-s 192\.168\.1\.50:37123 .*am stopservice' }).Count -eq 1) '无线 9C 透传失败'
    }

    Write-Host "run daily readonly offline: $passed passed, 0 failed"
} finally {
    Restore-TestEnv $savedEnv
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}
