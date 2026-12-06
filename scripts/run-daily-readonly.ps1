#Requires -Version 7.5
<#
一键日常只读任务编排器：严格只读白名单门禁、零重试、安全终态短路、批锁与脱敏简报。
#>
[CmdletBinding()]
param(
    [ValidateSet('', 'morning', 'social', 'builtin', 'shopping', 'search')][string]$Suite = '',
    [string[]]$Tasks = @(),
    [ValidateSet('per-task', 'single-session')][string]$SessionMode = 'per-task',
    [string]$Keyword = '',
    [ValidateRange(1, 60)][int]$TimeoutMin = 5,
    [bool]$ReturnHomeBetweenTasks = $true,
    [bool]$ManageGatewayLifecycle = $true,
    [string]$AdbCommand = 'adb',
    [string]$Serial = '',
    [ValidateRange(0, 65535)][int]$LocalPort = 0,
    [string]$BatchLockPath = '',
    [switch]$FailFast,
    [switch]$DryRun,
    [string]$Model = '',
    [string]$DispatchScriptPath = '',
    [string]$BootstrapScriptPath = '',
    [string]$LedgerPath = '',
    [string]$SummaryDir = '',
    [switch]$JsonSummary
)

$SerialWasExplicit = $PSBoundParameters.ContainsKey('Serial')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

if (-not (Get-Command Get-GatewayForegroundServiceState -CommandType Function -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot 'lib\dispatch-profile.ps1') }
if (-not (Get-Command Build-DailyJsonSummaryObject -CommandType Function -ErrorAction SilentlyContinue) -or
    -not (Get-Command Parse-DailySingleSessionItemReports -CommandType Function -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot 'lib\daily-readonly-summary.ps1') }

function Get-DailyReadonlyRegistry {
    $reg = [ordered]@{}
    foreach ($row in @(
        @('settings',     '系统状态只读核对',         'settings-state-check.md',          'com.android.settings',        $false, $false, ''),
        @('notifications','通知只读摘要',             'notifications-readonly-digest.md', 'com.android.settings',        $false, $false, ''),
        @('weather',      '天气只读核对',             'weather-readonly-check.md',        'com.vivo.weather',            $true,  $false, ''),
        @('calendar',     '日历只读前置核对',         'calendar-readonly-prepare.md',     'com.bbk.calendar',            $true,  $false, ''),
        @('clock',        '闹钟时钟只读前置核对',     'clock-readonly-prepare.md',        'com.android.BBKClock',        $true,  $false, ''),
        @('gallery',      '相册只读前置核对',         'gallery-readonly-check.md',        'com.vivo.gallery',            $true,  $false, ''),
        @('notes',        '原子笔记只读前置核对',     'notes-readonly-prepare.md',        'com.android.notes',           $true,  $false, ''),
        @('filemanager',  '文件管理只读前置核对',     'filemanager-readonly-prepare.md',  'com.android.filemanager',     $true,  $false, ''),
        @('calculator',   '计算器只读前置核对',       'calculator-readonly-prepare.md',   'com.android.bbkcalculator',   $true,  $false, ''),
        @('recorder',     '录音机只读前置核对',       'recorder-readonly-prepare.md',     'com.android.bbksoundrecorder',$true,  $false, ''),
        @('browser',      '浏览器只读前置核对',       'browser-readonly-prepare.md',      'com.vivo.browser',            $true,  $false, ''),
        @('music',        '音乐只读前置核对',         'music-readonly-prepare.md',        'com.android.bbkmusic',        $true,  $false, ''),
        @('xhs',          '小红书公开笔记只读摘要',   'm0-3-xhs-summary.md',              'com.xingin.xhs',              $true,  $true,  '东京三日游'),
        @('bili',         '哔哩哔哩公开视频只读浏览', 'bili-readonly-browse.md',          'tv.danmaku.bili',             $true,  $false, ''),
        @('bili-search',  '哔哩哔哩关键词只读搜索摘要','bili-search-summary.md',          'tv.danmaku.bili',             $true,  $true,  '东京三日游'),
        @('douyin',       '抖音公开推荐流只读浏览',   'douyin-readonly-browse.md',        'com.ss.android.ugc.aweme',    $true,  $false, ''),
        @('taobao',       '淘宝订单物流只读核对',     'taobao-order-readonly.md',         'com.taobao.taobao',           $true,  $false, ''),
        @('taobao-search','淘宝商品关键词只读搜索摘要','taobao-search-summary.md',         'com.taobao.taobao',           $true,  $true,  '无线鼠标'),
        @('jd',           '京东订单物流只读核对',     'm0-5-jd-order.md',                 'com.jingdong.app.mall',       $true,  $false, ''),
        @('wechat',       '微信只读前置结构核对',     'wechat-readonly-prepare.md',       'com.tencent.mm',              $true,  $false, '')
    )) {
        $reg[$row[0]] = [pscustomobject]@{
            Key=$row[0]; Name=$row[1]; TaskFile="scripts\tasks\$($row[2])"; AppPackage=$row[3]
            OpensUi=[bool]$row[4]; Readonly=$true; SupportsKeyword=[bool]$row[5]; DefaultKeyword=[string]$row[6]
        }
    }
    return $reg
}

function Get-DailyReadonlySuites {
    return [ordered]@{
        'morning'  = @('settings','weather','calendar','notifications')
        'social'   = @('xhs','bili','douyin')
        'builtin'  = @('settings','weather','recorder','browser','music','clock','calendar','gallery','calculator','filemanager','notes')
        'shopping' = @('taobao')
        'search'   = @('xhs','bili-search','taobao-search')
    }
}

function Stop-DailyBatchOwnedGatewayService {
    param([string]$AdbCommand = 'adb', [AllowEmptyString()][string]$Serial = '', [int]$TimeoutSec = 3)
    try { [void](Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments @('shell','run-as','dev.magina.gateway','am','stopservice','--user','0','-n','dev.magina.gateway/.GatewayService')) } catch {}
    $deadline = [DateTime]::UtcNow.AddSeconds([Math]::Max(0, $TimeoutSec)); $state = 'unknown'
    while ($true) {
        $state = Get-GatewayForegroundServiceState -AdbCommand $AdbCommand -Serial $Serial
        if ($state -ceq 'absent' -or [DateTime]::UtcNow -ge $deadline) { break }
        Start-Sleep -Milliseconds 250
    }
    return [pscustomobject]@{ Stopped = ($state -ceq 'absent'); FinalState = $state }
}

function ConvertFrom-DailyBootstrapResult {
    param([AllowNull()][AllowEmptyString()][string]$BootText, [int]$ExitCode = 0)
    $obj = $null
    try { if (-not [string]::IsNullOrWhiteSpace($BootText)) { $obj = $BootText | ConvertFrom-Json -Depth 6 } } catch {}
    $hasObj = ($null -ne $obj -and $obj -isnot [string] -and $obj -isnot [Array])
    $gp = { param($n) if ($hasObj -and $null -ne $obj.PSObject.Properties[$n]) { $obj.PSObject.Properties[$n].Value } else { $null } }
    $okRaw = & $gp 'Ok'; $hasOk = ($null -ne $okRaw -and $okRaw -is [bool])
    $stRaw = [string](& $gp 'Status')
    $st = if (-not [string]::IsNullOrWhiteSpace($stRaw)) { $stRaw } elseif ($hasObj -and -not $hasOk) { 'invalid-bootstrap-json' } else { "exit-$ExitCode" }
    return [pscustomobject]@{ Ok = ($ExitCode -eq 0 -and $hasOk -and [bool]$okRaw); ColdStarted = [bool](& $gp 'ColdStarted'); ReturnedHome = [bool](& $gp 'ReturnedHome'); Status = $st }
}

function Resolve-DailyReadonlyTaskPlan {
    param([Parameter(Mandatory)][string]$RepoRoot, [string]$Suite = '', [string[]]$Tasks = @())
    $reg = Get-DailyReadonlyRegistry; $suites = Get-DailyReadonlySuites
    $hasSuite = -not [string]::IsNullOrWhiteSpace($Suite)
    $rawTasks = @($Tasks | Where-Object { $null -ne $_ } | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($hasSuite -and $rawTasks.Count -gt 0) { throw '不能同时指定 -Suite 与 -Tasks，请二选一。' }
    if (-not $hasSuite -and $rawTasks.Count -eq 0) { throw '必须指定 -Suite（morning/social/builtin/shopping/search）或 -Tasks（只读任务键列表）之一。' }

    $mode = ''; $tag = ''; $reqKeys = @()
    if ($hasSuite) {
        $sk = $Suite.Trim().ToLowerInvariant()
        if (-not $suites.Contains($sk)) { throw "未知套餐 -Suite：$Suite（允许值：$((@($suites.Keys) -join ', '))）" }
        $mode = "suite:$sk"; $tag = $sk; $reqKeys = @($suites[$sk])
    } else { $mode = 'custom'; $reqKeys = $rawTasks }

    $allowed = (@($reg.Keys) -join ', ')
    $items = [Collections.Generic.List[object]]::new()
    foreach ($rk in $reqKeys) {
        $k = $rk.Trim().ToLowerInvariant()
        if (-not $reg.Contains($k)) { throw "拒绝非白名单/写操作任务：'$rk'（仅允许只读白名单任务键：$allowed）" }
        $s = $reg[$k]
        if (-not [bool]$s.Readonly) { throw "任务 '$k' 未标记为纯只读，拒绝调度。" }
        $fp = Join-Path $RepoRoot $s.TaskFile
        if (-not (Test-Path -LiteralPath $fp -PathType Leaf)) { throw "白名单任务卡文件不存在：$($s.TaskFile)" }
        $items.Add([pscustomobject]@{ Key=$s.Key; Name=$s.Name; TaskFile=$s.TaskFile; FullTaskPath=$fp; AppPackage=$s.AppPackage; OpensUi=[bool]$s.OpensUi; Readonly=[bool]$s.Readonly; SupportsKeyword=[bool]$s.SupportsKeyword; DefaultKeyword=[string]$s.DefaultKeyword })
    }
    if ([string]::IsNullOrWhiteSpace($tag)) {
        $ko = @($items | ForEach-Object Key)
        $tag = [regex]::Replace($(if ($ko.Count -le 3) { $ko -join '-' } else { "custom-$($ko.Count)tasks" }), '[^A-Za-z0-9._-]', '-')
        if ($tag.Length -gt 40) { $tag = $tag.Substring(0, 40).TrimEnd('-') }
    }
    return [pscustomobject]@{ Mode = $mode; Tag = $tag; Items = @($items.ToArray()) }
}

function New-DailyParameterizedTaskFile {
    param([string]$SourcePath, [string]$TempDir, [string]$TaskKey, [string]$DefaultKeyword, [string]$Keyword)
    if ($Keyword -match '[\r\n\0]') { throw '-Keyword 不得包含换行或控制字符。' }
    $trim = $Keyword.Trim()
    if ([string]::IsNullOrWhiteSpace($trim)) { throw '-Keyword 不能为空白。' }
    if ($trim.Length -gt 60) { throw "-Keyword 过长（最多 60 字符，当前 $($trim.Length)）。" }
    New-Item -ItemType Directory -Force -Path $TempDir | Out-Null
    $dj = ($DefaultKeyword | ConvertTo-Json); $tj = ($trim | ConvertTo-Json)
    $u = [IO.File]::ReadAllText($SourcePath, [Text.UTF8Encoding]::new($false, $true))
    $u = $u.Replace('"keyword": ' + $dj, '"keyword": ' + $tj).Replace('"keyword":' + $dj, '"keyword":' + $tj).
        Replace([Uri]::EscapeDataString($DefaultKeyword), [Uri]::EscapeDataString($trim)).Replace($DefaultKeyword, $trim)
    $tp = Join-Path $TempDir ("daily-task-{0}-{1}.md" -f [guid]::NewGuid().ToString('N'), $TaskKey)
    [IO.File]::WriteAllText($tp, $u, [Text.UTF8Encoding]::new($false))
    return $tp
}

function Try-ParseDailyInt64([AllowNull()][AllowEmptyString()][string]$Raw) {
    if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
    [int64]$v = 0
    if ([int64]::TryParse($Raw.Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return $null
}

function Get-DailyDispatchObservation {
    param([AllowEmptyCollection()][string[]]$Lines)
    if ($null -eq $Lines -or $Lines.Count -eq 0) { return '' }
    $col = [Collections.Generic.List[string]]::new(); $cap = $false
    foreach ($line in $Lines) {
        $t = [string]$line
        if (-not $cap) {
            if ($t -match '^\s*[*_`]{0,3}(?:关键观察|待处理前置条件)[：:]\s*(.*)$') { $cap = $true; if ($Matches[1].Trim()) { $col.Add($Matches[1].Trim()) }; continue }
            if ($t -match '^\s*预检失败[：:]\s*(.+)$') { $col.Add($Matches[1].Trim()); break }
        } else {
            if ($t -match '^\s*[*_`]{0,3}(?:新坑|剩余步骤|屏幕现状)[：:]' -or $t -match '^(?:note|fail_reason|trace|health_snapshot):|^>>>|^─{3,}') { break }
            if ($t.Trim()) { $col.Add($t.Trim()) }
        }
    }
    if ($col.Count -eq 0) { return '' }
    return ConvertTo-DailyDesensitizedText -Text ($col -join "`n") -MaxLength 600
}

function Get-DailyShortCircuitReasonFromOutcome {
    param([AllowEmptyString()][string]$Result, [AllowEmptyString()][string]$FailReason, [AllowEmptyString()][string]$DispatchText, [int]$ExitCode = 0)
    $r = if ([string]::IsNullOrWhiteSpace($FailReason)) { '' } else { $FailReason.Trim().ToLowerInvariant() }
    if ($r -in @('safety-denied','perm-missing')) { return $r }
    if ($Result -in @('success','paused','dry-run') -and $ExitCode -eq 0) { return '' }
    if (-not [string]::IsNullOrWhiteSpace($DispatchText)) {
        if ($DispatchText -match '(?m)^fail_reason:\s*(safety-denied|perm-missing)\b') { return $Matches[1].ToLowerInvariant() }
        if ($DispatchText -match '(?<![A-Z0-9_])E_PERM_MISSING(?![A-Z0-9_])') { return 'perm-missing' }
        if ($DispatchText -match '(?<![A-Z0-9_])E_BLOCKED(?![A-Z0-9_])' -and $DispatchText -notmatch 'test-control') { return 'safety-denied' }
    }
    return ''
}

function New-DailyItemResult {
    param([int]$Index, $Item, [string]$Slug, [string]$Result, [string]$FailReason = '', $DurS = $null, $Turns = $null, $InTok = $null, $OutTok = $null, $CacheRead = $null,
          [string]$TraceFile = '', [string]$Note = '', [string]$Observation = '', [bool]$BootstrapInvoked = $false, [bool]$ReturnedHome = $false, [string]$BootstrapStatus = '', $ExitCode = $null)
    [pscustomobject]@{
        Index=$Index; Key=$Item.Key; Name=$Item.Name; Slug=$Slug; Result=$Result; FailReason=$FailReason
        DurS=$DurS; Turns=$Turns; InTok=$InTok; OutTok=$OutTok; CacheRead=$CacheRead; TraceFile=$TraceFile
        Note=$Note; Observation=$Observation; BootstrapInvoked=$BootstrapInvoked; ReturnedHome=$ReturnedHome; BootstrapStatus=$BootstrapStatus; ExitCode=$ExitCode
    }
}

function Invoke-DailyReadonlyOrchestration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [ValidateSet('', 'morning', 'social', 'builtin', 'shopping', 'search')][string]$Suite = '',
        [string[]]$Tasks = @(),
        [ValidateSet('per-task', 'single-session')][string]$SessionMode = 'per-task',
        [string]$Keyword = '',
        [ValidateRange(1, 60)][int]$TimeoutMin = 5,
        [bool]$ReturnHomeBetweenTasks = $true,
        [bool]$ManageGatewayLifecycle = $true,
        [string]$AdbCommand = 'adb',
        [AllowEmptyString()][string]$Serial = '',
        [switch]$HasExplicitSerial,
        [ValidateRange(0, 65535)][int]$LocalPort = 0,
        [string]$BatchLockPath = '',
        [switch]$FailFast,
        [switch]$DryRun,
        [string]$Model = '',
        [string]$DispatchScriptPath = '',
        [string]$BootstrapScriptPath = '',
        [string]$LedgerPath = '',
        [string]$SummaryDir = '',
        [switch]$JsonSummary
    )
    if ($PSBoundParameters.ContainsKey('Serial') -and -not $PSBoundParameters.ContainsKey('HasExplicitSerial')) { $HasExplicitSerial = $true }
    if ($HasExplicitSerial -or -not [string]::IsNullOrEmpty($Serial)) { $Serial = Assert-GatewayValidSerial -Serial $Serial }
    if ($LocalPort -ne 0 -and ($LocalPort -lt 1024 -or $LocalPort -gt 65535)) { throw "本地转发端口（-LocalPort）必须在 1024..65535 范围内（实际：$LocalPort）。" }

    $pwsh = (Get-Process -Id $PID).Path
    $resDispatch = if ($DispatchScriptPath) { $DispatchScriptPath } else { Join-Path $RepoRoot 'scripts\dispatch.ps1' }
    $resBoot = if ($BootstrapScriptPath) { $BootstrapScriptPath } else { Join-Path $RepoRoot 'scripts\bootstrap-gateway.ps1' }
    $resLedger = if ($LedgerPath) { $LedgerPath } else { Join-Path $RepoRoot 'docs\runs\ledger.csv' }
    $resSumDir = if ($SummaryDir) { $SummaryDir } else { Join-Path $RepoRoot 'docs\runs\traces' }
    if (-not (Test-Path -LiteralPath $resDispatch -PathType Leaf)) { throw "派单脚本不存在：$resDispatch" }
    if (-not $DryRun -and ($ReturnHomeBetweenTasks -or $ManageGatewayLifecycle) -and -not (Test-Path -LiteralPath $resBoot -PathType Leaf)) { throw "冷态起服/回桌面脚本不存在：$resBoot" }

    $plan = Resolve-DailyReadonlyTaskPlan -RepoRoot $RepoRoot -Suite $Suite -Tasks $Tasks
    if ($SessionMode -ceq 'single-session') { [void](Test-DailySingleSessionPlanEligible -Items $plan.Items) }
    $runStamp = Get-Date -Format 'yyyyMMdd-HHmmss'; $startedAtIso = Get-Date -Format 's'; $batchId = "daily-$runStamp-$($plan.Tag)"
    $checksDir = Join-Path $RepoRoot '.checks'
    $resLock = if ($BatchLockPath) { $BatchLockPath } else { Join-Path $checksDir 'daily-readonly.lock' }
    $tempFiles = [Collections.Generic.List[string]]::new(); $results = [Collections.Generic.List[object]]::new()
    $scReason = ''; $scFail = ''; $lastPkg = ''; $batchOwned = $false; $lockStream = $null; $sessionTotals = $null; $resolvedSerial = ''
    $lifecycle = if ($DryRun) { 'dry_run' } elseif (-not $ManageGatewayLifecycle) { 'managed_per_task' } else { 'pending' }
    $keyCounts = @{}; foreach ($it in $plan.Items) { $keyCounts[$it.Key] = $(if ($keyCounts.ContainsKey($it.Key)) { $keyCounts[$it.Key] + 1 } else { 1 }) }

    if (-not $DryRun) {
        $ld = Split-Path -Parent $resLock; if ($ld) { New-Item -ItemType Directory -Force -Path $ld | Out-Null }
        try { $lockStream = [IO.File]::Open($resLock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch { throw "已有另一个日常只读编排批次正在运行（锁文件：$resLock）：$($_.Exception.Message)" }
    }

    $invokeDispatch = {
        param([string]$taskFile, [string]$slug)
        $dArgs = @('-TaskFile', $taskFile, '-Slug', $slug, '-TimeoutMin', "$TimeoutMin")
        if ($resolvedSerial) { $dArgs += @('-Serial', $resolvedSerial) } elseif ($DryRun -and $HasExplicitSerial) { $dArgs += @('-Serial', $Serial) }
        if ($LocalPort -gt 0) { $dArgs += @('-LocalPort', "$LocalPort") }
        if ($Model) { $dArgs += @('-Model', $Model) }
        if ($DryRun) { $dArgs += '-DryRun' }
        $beforeCount = @(if (-not $DryRun) { Read-DispatchLedgerRows -Path $resLedger }).Count
        $sw = [Diagnostics.Stopwatch]::StartNew(); $global:LASTEXITCODE = 0
        $lines = @(& $pwsh -NoProfile -File $resDispatch @dArgs 2>&1 | ForEach-Object { "$_" })
        $ec = $LASTEXITCODE; $sw.Stop()
        $after = @(if (-not $DryRun) { Read-DispatchLedgerRows -Path $resLedger })
        $newRows = @(if ($after.Count -gt $beforeCount) { $after[$beforeCount..($after.Count - 1)] })
        $bySlug = @($newRows | Where-Object { (Get-ObjectPropString $_ 'slug') -ceq $slug })
        return [pscustomobject]@{ Lines=$lines; Text=($lines -join "`n"); ExitCode=$ec; ElapsedSec=[int64][Math]::Round($sw.Elapsed.TotalSeconds); NewRows=$newRows; BySlug=$bySlug }
    }

    try {
        if (-not $DryRun) {
            Assert-GatewayLocalAdbServer
            $dev = Resolve-GatewayAdbDeviceTarget -AdbCommand $AdbCommand -Serial $Serial -HasExplicitSerial:$HasExplicitSerial
            if (-not $dev.Ok) { throw $dev.Message }
            $resolvedSerial = $dev.Serial
        }
        $prewarmFailed = $false
        if (-not $DryRun -and $ManageGatewayLifecycle) {
            $bArgs = @('-NoProfile','-File',$resBoot,'-Json','-Serial',$resolvedSerial) + $(if ($ReturnHomeBetweenTasks) { @('-ReturnHome') } else { @() })
            $global:LASTEXITCODE = 0
            $bLines = @(& $pwsh @bArgs 2>&1 | ForEach-Object { "$_" }); $bExit = $LASTEXITCODE
            $bp = ConvertFrom-DailyBootstrapResult -BootText (($bLines -join "`n").Trim()) -ExitCode $bExit
            if ($bp.Ok) {
                $batchOwned = [bool]$bp.ColdStarted; $lifecycle = if ($bp.ColdStarted) { 'cold_started' } else { 'borrowed_existing' }
                if ($bp.ColdStarted -and $bp.ReturnedHome) { $lastPkg = '' }
            } else {
                $scReason = "batch-bootstrap-failed:$($bp.Status)"; $lifecycle = 'bootstrap_failed'; $prewarmFailed = $true
                for ($i = 0; $i -lt $plan.Items.Count; $i++) {
                    $it = $plan.Items[$i]; $sfx = if ($keyCounts[$it.Key] -gt 1) { "$runStamp-$($i + 1)" } else { $runStamp }
                    $results.Add((New-DailyItemResult ($i + 1) $it "m3-daily-$($it.Key)-$sfx" 'not_executed' 'batch-bootstrap-failed' -Note "批次前置网关预热失败（$($bp.Status)）" -ExitCode $bExit))
                }
            }
        }

        if (-not $prewarmFailed -and $SessionMode -ceq 'single-session') {
            $batchSlug = "m3-daily-batch-$($plan.Tag)-$runStamp"
            $sItems = @(foreach ($it in $plan.Items) {
                $tf = $it.FullTaskPath
                if ($it.SupportsKeyword -and -not [string]::IsNullOrWhiteSpace($Keyword)) {
                    $tf = New-DailyParameterizedTaskFile -SourcePath $it.FullTaskPath -TempDir $checksDir -TaskKey $it.Key -DefaultKeyword $it.DefaultKeyword -Keyword $Keyword
                    $tempFiles.Add($tf)
                }
                [pscustomobject]@{ Key=$it.Key; Name=$it.Name; AppPackage=$it.AppPackage; OpensUi=$it.OpensUi; SourceContent=[IO.File]::ReadAllText($tf, [Text.UTF8Encoding]::new($false, $true)) }
            })
            $sc = Build-DailySingleSessionTaskContent -Tag $plan.Tag -Items $sItems -ReturnHomeBetweenTasks $ReturnHomeBetweenTasks -FailFast:([bool]$FailFast)
            New-Item -ItemType Directory -Force -Path $checksDir | Out-Null
            $sPath = Join-Path $checksDir ("daily-session-{0}-{1}.md" -f [guid]::NewGuid().ToString('N'), $plan.Tag)
            [IO.File]::WriteAllText($sPath, $sc + "`n", [Text.UTF8Encoding]::new($false)); $tempFiles.Add($sPath)
            $run = & $invokeDispatch $sPath $batchSlug
            if ($DryRun) {
                $dr = if ($run.ExitCode -eq 0) { 'dry-run' } else { 'fail' }
                $dfr = if ($run.ExitCode -eq 0) { '' } else { "dry-run-exit-$($run.ExitCode)" }
                $sessionTotals = [pscustomobject]@{ total_dur_s=$run.ElapsedSec; total_in_tok=[int64]0; total_out_tok=[int64]0; total_cache_read=[int64]0; total_uncached_in_tok=[int64]0; dispatch_count=1 }
                for ($i = 0; $i -lt $plan.Items.Count; $i++) {
                    $results.Add((New-DailyItemResult ($i + 1) $plan.Items[$i] $batchSlug $dr $dfr -Note "single-session batch=$batchSlug" -ExitCode $run.ExitCode))
                }
            } else {
                $row = $null; $ambNote = ''
                if ($run.BySlug.Count -eq 1) { $row = $run.BySlug[0] }
                elseif ($run.BySlug.Count -gt 1) { $ambNote = "ledger_ambiguous(count=$($run.BySlug.Count))" }
                elseif ($run.NewRows.Count -gt 0) { $ambNote = 'ledger_slug_missing' }
                else { $ambNote = 'ledger_row_missing' }

                $sRes = ''; $sFail = ''; $sDur = $run.ElapsedSec; [int64]$sIn = 0; [int64]$sOut = 0; [int64]$sCache = 0; [int64]$sUnc = 0; $sTrace = ''
                if ($null -ne $row) {
                    $sRes = Get-ObjectPropString $row 'result'; $sFail = Get-ObjectPropString $row 'fail_reason'; $sTrace = Get-ObjectPropString $row 'trace_file'
                    $pd = Try-ParseDailyInt64 (Get-ObjectPropString $row 'dur_s'); if ($null -ne $pd) { $sDur = $pd }
                    $pi = Try-ParseDailyInt64 (Get-ObjectPropString $row 'in_tok'); if ($null -ne $pi -and $pi -ge 0) { $sIn = $pi }
                    $po = Try-ParseDailyInt64 (Get-ObjectPropString $row 'out_tok'); if ($null -ne $po -and $po -ge 0) { $sOut = $po }
                    $pc = Try-ParseDailyInt64 (Get-ObjectPropString $row 'cache_read'); if ($null -ne $pc -and $pc -ge 0) { $sCache = $pc }
                    if ($null -ne $pi -and $pi -ge 0) { $sUnc = [Math]::Max([int64]0, $sIn - $sCache) }
                } else {
                    $sRes = if ($run.Text -match '派单结果：([A-Za-z0-9_-]+)') { $Matches[1] } elseif ($run.ExitCode -eq 0) { 'success' } else { 'fail' }
                    if ($run.Text -match '(?m)^fail_reason:\s*([A-Za-z0-9_-]+)') { $sFail = $Matches[1] }
                }
                $hs = Get-DailyShortCircuitReasonFromOutcome -Result $sRes -FailReason $sFail -DispatchText $run.Text -ExitCode $run.ExitCode
                if ([string]::IsNullOrWhiteSpace($sFail) -and $hs) { $sFail = $hs }
                if ($hs) { $scReason = "safety-short-circuit:batch($hs)"; $scFail = "short-circuited-by-$hs" }
                $sessionTotals = [pscustomobject]@{ total_dur_s=$sDur; total_in_tok=$sIn; total_out_tok=$sOut; total_cache_read=$sCache; total_uncached_in_tok=$sUnc; dispatch_count=1 }
                foreach ($pi in @(Parse-DailySingleSessionItemReports -DispatchLines $run.Lines -Items $plan.Items -DispatchResult $sRes -DispatchFailReason $sFail -HardStopReason $hs -FailFast:([bool]$FailFast) -BatchSlug $batchSlug -TraceFile $sTrace)) {
                    if ($ambNote) { $pi.Note = "$($pi.Note) | $ambNote" }
                    $results.Add($pi)
                }
            }
        } elseif (-not $prewarmFailed) {
            for ($i = 0; $i -lt $plan.Items.Count; $i++) {
                $it = $plan.Items[$i]; $idx = $i + 1
                $slug = "m3-daily-$($it.Key)-$(if ($keyCounts[$it.Key] -gt 1) { "$runStamp-$idx" } else { $runStamp })"
                if ($scReason) {
                    $results.Add((New-DailyItemResult $idx $it $slug 'skipped' $scFail -Note "因前序任务短路跳过（$scReason）")); continue
                }
                $bInv = $false; $rHome = $false; $bStat = ''
                if ($ReturnHomeBetweenTasks -and $it.OpensUi -and $lastPkg -and ($it.AppPackage -cne $lastPkg)) {
                    if ($DryRun) { $bStat = 'dry-run-planned' }
                    else {
                        $bInv = $true; $global:LASTEXITCODE = 0
                        $bl = @(& $pwsh -NoProfile -File $resBoot -Serial $resolvedSerial -ReturnHome -Json 2>&1 | ForEach-Object { "$_" })
                        $be = $LASTEXITCODE; $bp = ConvertFrom-DailyBootstrapResult -BootText (($bl -join "`n").Trim()) -ExitCode $be
                        $bStat = $bp.Status
                        if ($bp.Ok) { $rHome = $bp.ReturnedHome; if ($rHome) { $lastPkg = '' } }
                        else {
                            Write-Warning "切换至 $($it.Key) 前调用 bootstrap-gateway.ps1 -ReturnHome 失败（$bStat）。"
                            if ($FailFast) {
                                $scReason = "bootstrap-fail:$($it.Key)($bStat)"; $scFail = 'bootstrap-failed'
                                $results.Add((New-DailyItemResult $idx $it $slug 'skipped' 'bootstrap-failed' -Note "因前序回桌面失败且启用 -FailFast 跳过（$bStat）" -BootstrapInvoked $true -BootstrapStatus $bStat -ExitCode $be))
                                continue
                            }
                        }
                    }
                }
                $tf = $it.FullTaskPath
                if ($it.SupportsKeyword -and -not [string]::IsNullOrWhiteSpace($Keyword)) {
                    $tf = New-DailyParameterizedTaskFile -SourcePath $it.FullTaskPath -TempDir $checksDir -TaskKey $it.Key -DefaultKeyword $it.DefaultKeyword -Keyword $Keyword
                    $tempFiles.Add($tf)
                }
                $run = & $invokeDispatch $tf $slug
                if ($it.OpensUi) { $lastPkg = $it.AppPackage }
                $row = if (-not $DryRun -and $run.NewRows.Count -gt 0) { if ($run.BySlug.Count -gt 0) { $run.BySlug[-1] } else { $run.NewRows[-1] } } else { $null }

                $res = ''; $fr = ''; $dur = $null; $turns = $null; $inT = $null; $outT = $null; $cr = $null; $trace = ''; $note = ''
                if ($DryRun) {
                    $res = if ($run.ExitCode -eq 0) { 'dry-run' } else { 'fail' }
                    $fr = if ($run.ExitCode -eq 0) { '' } else { "dry-run-exit-$($run.ExitCode)" }; $dur = $run.ElapsedSec
                } elseif ($null -ne $row) {
                    $res = Get-ObjectPropString $row 'result'; $fr = Get-ObjectPropString $row 'fail_reason'
                    $dur = Try-ParseDailyInt64 (Get-ObjectPropString $row 'dur_s'); $turns = Try-ParseDailyInt64 (Get-ObjectPropString $row 'turns')
                    $inT = Try-ParseDailyInt64 (Get-ObjectPropString $row 'in_tok'); $outT = Try-ParseDailyInt64 (Get-ObjectPropString $row 'out_tok')
                    $cr = Try-ParseDailyInt64 (Get-ObjectPropString $row 'cache_read'); $trace = Get-ObjectPropString $row 'trace_file'
                    $note = ConvertTo-DailyDesensitizedText -Text (Get-ObjectPropString $row 'note') -MaxLength 240
                } else {
                    $res = if ($run.Text -match '派单结果：([A-Za-z0-9_-]+)') { $Matches[1] } elseif ($run.ExitCode -eq 0) { 'success' } else { 'fail' }
                    if ($run.Text -match '(?m)^fail_reason:\s*([A-Za-z0-9_-]+)') { $fr = $Matches[1] }
                    $dur = $run.ElapsedSec
                    if ($run.Text -match '(?m)^note:\s*(.+)$') { $note = ConvertTo-DailyDesensitizedText -Text $Matches[1].Trim() -MaxLength 240 }
                }
                $hs = Get-DailyShortCircuitReasonFromOutcome -Result $res -FailReason $fr -DispatchText $run.Text -ExitCode $run.ExitCode
                if ([string]::IsNullOrWhiteSpace($fr) -and $hs) { $fr = $hs }
                $obs = if ($DryRun) { '' } else { Get-DailyDispatchObservation -Lines $run.Lines }
                $results.Add((New-DailyItemResult $idx $it $slug $res $fr $dur $turns $inT $outT $cr $trace $note $obs $bInv $rHome $bStat $run.ExitCode))

                if (-not $DryRun -and $hs) { $scReason = "safety-short-circuit:$($it.Key)($hs)"; $scFail = "short-circuited-by-$hs" }
                elseif ($FailFast -and ($run.ExitCode -ne 0 -or $res -notin @('success','paused','dry-run'))) {
                    $scReason = "fail-fast:$($it.Key)($(if ($fr) { "$res/$fr" } else { $res }))"; $scFail = 'fail-fast-skipped'
                }
            }
        }
    } finally {
        if ($batchOwned) {
            try {
                $sr = Stop-DailyBatchOwnedGatewayService -AdbCommand $AdbCommand -Serial $resolvedSerial; $batchOwned = $false
                if ($sr.Stopped) { $lifecycle = 'cold_started_and_stopped' }
                else { $lifecycle = 'cold_started_stop_unverified'; Write-Warning "批次冷态起服的 GatewayService 停止后未能验证为 absent（当前状态：$($sr.FinalState)）。" }
            } catch { $batchOwned = $false; $lifecycle = 'cold_started_stop_unverified'; Write-Warning "批次清理 GatewayService 失败：$($_.Exception.Message)" }
        }
        foreach ($tmp in $tempFiles) { if ($tmp -and (Test-Path -LiteralPath $tmp -PathType Leaf)) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
        if ($null -ne $lockStream) { try { $lockStream.Dispose() } catch {}; $lockStream = $null }
    }

    $ok = (@($results | Where-Object { $_.Result -notin @('success','paused','dry-run','skipped') }).Count -eq 0 -and [string]::IsNullOrWhiteSpace($scReason))
    $sumFile = "daily-$runStamp-$($plan.Tag).md"; $sumPath = ''
    $jFile = if ($JsonSummary) { "daily-$runStamp-$($plan.Tag).json" } else { '' }; $jPath = ''
    if (-not $DryRun) {
        New-Item -ItemType Directory -Force -Path $resSumDir | Out-Null
        $sumPath = Join-Path $resSumDir $sumFile
        $md = Build-DailyMarkdownSummary -RunStamp $runStamp -StartedAtIso $startedAtIso -Mode $plan.Mode -Tag $plan.Tag -Keyword $Keyword `
            -TimeoutMin $TimeoutMin -ReturnHomeBetweenTasks $ReturnHomeBetweenTasks -FailFast:([bool]$FailFast) -ShortCircuitReason $scReason `
            -Results $results.ToArray() -BatchId $batchId -GatewayLifecycle $lifecycle -SessionMode $SessionMode -SessionTotals $sessionTotals
        [IO.File]::WriteAllText($sumPath, $md + "`n", [Text.UTF8Encoding]::new($false))
        if ($JsonSummary) {
            $jPath = Join-Path $resSumDir $jFile
            $jObj = Build-DailyJsonSummaryObject -RunStamp $runStamp -StartedAtIso $startedAtIso -Mode $plan.Mode -Tag $plan.Tag -Ok $ok `
                -GatewayLifecycle $lifecycle -ShortCircuitReason $scReason -Results $results.ToArray() -BatchId $batchId -SessionMode $SessionMode -SessionTotals $sessionTotals
            [IO.File]::WriteAllText($jPath, ($jObj | ConvertTo-Json -Depth 6) + "`n", [Text.UTF8Encoding]::new($false))
        }
    }
    return [pscustomobject]@{
        Ok=$ok; BatchId=$batchId; RunStamp=$runStamp; Mode=$plan.Mode; Tag=$plan.Tag; SessionMode=$SessionMode; DryRun=[bool]$DryRun
        GatewayLifecycle=$lifecycle; ShortCircuitReason=$scReason; SummaryFileName=$sumFile; SummaryPath=$sumPath
        JsonSummaryFileName=$jFile; JsonSummaryPath=$jPath; Results=$results.ToArray()
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $run = Invoke-DailyReadonlyOrchestration -RepoRoot (Split-Path $PSScriptRoot -Parent) -Suite $Suite -Tasks $Tasks -SessionMode $SessionMode `
        -Keyword $Keyword -TimeoutMin $TimeoutMin -ReturnHomeBetweenTasks $ReturnHomeBetweenTasks -ManageGatewayLifecycle $ManageGatewayLifecycle `
        -AdbCommand $AdbCommand -Serial $Serial -HasExplicitSerial:$SerialWasExplicit -LocalPort $LocalPort -BatchLockPath $BatchLockPath `
        -FailFast:$FailFast -DryRun:$DryRun -Model $Model -DispatchScriptPath $DispatchScriptPath -BootstrapScriptPath $BootstrapScriptPath `
        -LedgerPath $LedgerPath -SummaryDir $SummaryDir -JsonSummary:$JsonSummary
    $hdr = if ($run.DryRun) { '日常只读编排（DryRun）' } else { '日常只读编排汇总' }
    Write-Host ("{0}：mode={1}, tag={2}, session_mode={3}, total={4}" -f $hdr, $run.Mode, $run.Tag, $run.SessionMode, $run.Results.Count) -ForegroundColor Cyan
    $run.Results | Select-Object Index, Key, Result, FailReason, DurS, Turns, InTok, OutTok, ReturnedHome | Format-Table -AutoSize
    if ($run.ShortCircuitReason) { Write-Host ("短路原因：{0}" -f $run.ShortCircuitReason) -ForegroundColor Yellow }
    if ($run.DryRun) {
        Write-Host ("[DryRun] 跳过写入简报（目标文件名：{0}）" -f $run.SummaryFileName) -ForegroundColor DarkGray
        if ($run.JsonSummaryFileName) { Write-Host ("[DryRun] 跳过写入 JSON 简报（目标文件名：{0}）" -f $run.JsonSummaryFileName) -ForegroundColor DarkGray }
    } else {
        Write-Host ("简报已写入：{0}" -f $run.SummaryFileName) -ForegroundColor Green
        if ($run.JsonSummaryFileName) { Write-Host ("JSON 简报已写入：{0}" -f $run.JsonSummaryFileName) -ForegroundColor Green }
    }
    if ($run.Ok) { exit 0 } else { exit 1 }
}
