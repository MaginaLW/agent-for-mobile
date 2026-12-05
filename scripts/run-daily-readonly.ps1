#Requires -Version 7.5
<#
一键日常只读任务编排器。

严格只读白名单门禁：仅允许调度注册表内已审核的只读任务卡，拒绝任何非白名单、写操作或已排除应用任务。
逐项串行调用 scripts/dispatch.ps1，单次派单失败绝不自动重发同一任务；遇 safety-denied / perm-missing
或启用 -FailFast 时立即短路后续任务；切不同 UI App 前默认调用 scripts/bootstrap-gateway.ps1 -ReturnHome -Json
清离留置前台；收尾从台账与输出聚合脱敏 Markdown 简报写入 docs/runs/traces/daily-<yyyyMMdd-HHmmss>-<tag>.md
并在终端输出总览表。

用法：
  scripts/run-daily-readonly.ps1 -Suite morning
  scripts/run-daily-readonly.ps1 -Suite social -Keyword "京都红叶"
  scripts/run-daily-readonly.ps1 -Tasks settings,weather,clock -TimeoutMin 5 -FailFast
  scripts/run-daily-readonly.ps1 -Suite builtin -DryRun
#>
[CmdletBinding()]
param(
    [ValidateSet('', 'morning', 'social', 'builtin', 'shopping')]
    [string]$Suite = '',
    [string[]]$Tasks = @(),
    [string]$Keyword = '',
    [ValidateRange(1, 60)]
    [int]$TimeoutMin = 5,
    [bool]$ReturnHomeBetweenTasks = $true,
    [bool]$ManageGatewayLifecycle = $true,
    [string]$AdbCommand = 'adb',
    [string]$BatchLockPath = '',
    [switch]$FailFast,
    [switch]$DryRun,
    [string]$Model = '',
    [string]$DispatchScriptPath = '',
    [string]$BootstrapScriptPath = '',
    [string]$LedgerPath = '',
    [string]$SummaryDir = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

if (-not (Get-Command Get-GatewayForegroundServiceState -CommandType Function -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'lib\dispatch-profile.ps1')
}

function Get-DailyReadonlyRegistry {
    return [ordered]@{
        'settings' = [pscustomobject]@{
            Key             = 'settings'
            Name            = '系统状态只读核对'
            TaskFile        = 'scripts\tasks\settings-state-check.md'
            AppPackage      = 'com.android.settings'
            OpensUi         = $false
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'notifications' = [pscustomobject]@{
            Key             = 'notifications'
            Name            = '通知只读摘要'
            TaskFile        = 'scripts\tasks\notifications-readonly-digest.md'
            AppPackage      = 'com.android.settings'
            OpensUi         = $false
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'weather' = [pscustomobject]@{
            Key             = 'weather'
            Name            = '天气只读核对'
            TaskFile        = 'scripts\tasks\weather-readonly-check.md'
            AppPackage      = 'com.vivo.weather'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'calendar' = [pscustomobject]@{
            Key             = 'calendar'
            Name            = '日历只读前置核对'
            TaskFile        = 'scripts\tasks\calendar-readonly-prepare.md'
            AppPackage      = 'com.bbk.calendar'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'clock' = [pscustomobject]@{
            Key             = 'clock'
            Name            = '闹钟时钟只读前置核对'
            TaskFile        = 'scripts\tasks\clock-readonly-prepare.md'
            AppPackage      = 'com.android.BBKClock'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'gallery' = [pscustomobject]@{
            Key             = 'gallery'
            Name            = '相册只读前置核对'
            TaskFile        = 'scripts\tasks\gallery-readonly-check.md'
            AppPackage      = 'com.vivo.gallery'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'notes' = [pscustomobject]@{
            Key             = 'notes'
            Name            = '原子笔记只读前置核对'
            TaskFile        = 'scripts\tasks\notes-readonly-prepare.md'
            AppPackage      = 'com.android.notes'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'filemanager' = [pscustomobject]@{
            Key             = 'filemanager'
            Name            = '文件管理只读前置核对'
            TaskFile        = 'scripts\tasks\filemanager-readonly-prepare.md'
            AppPackage      = 'com.android.filemanager'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'calculator' = [pscustomobject]@{
            Key             = 'calculator'
            Name            = '计算器只读前置核对'
            TaskFile        = 'scripts\tasks\calculator-readonly-prepare.md'
            AppPackage      = 'com.android.bbkcalculator'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'recorder' = [pscustomobject]@{
            Key             = 'recorder'
            Name            = '录音机只读前置核对'
            TaskFile        = 'scripts\tasks\recorder-readonly-prepare.md'
            AppPackage      = 'com.android.bbksoundrecorder'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'browser' = [pscustomobject]@{
            Key             = 'browser'
            Name            = '浏览器只读前置核对'
            TaskFile        = 'scripts\tasks\browser-readonly-prepare.md'
            AppPackage      = 'com.vivo.browser'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'music' = [pscustomobject]@{
            Key             = 'music'
            Name            = '音乐只读前置核对'
            TaskFile        = 'scripts\tasks\music-readonly-prepare.md'
            AppPackage      = 'com.android.bbkmusic'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'xhs' = [pscustomobject]@{
            Key             = 'xhs'
            Name            = '小红书公开笔记只读摘要'
            TaskFile        = 'scripts\tasks\m0-3-xhs-summary.md'
            AppPackage      = 'com.xingin.xhs'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $true
            DefaultKeyword  = '东京三日游'
        }
        'bili' = [pscustomobject]@{
            Key             = 'bili'
            Name            = '哔哩哔哩公开视频只读浏览'
            TaskFile        = 'scripts\tasks\bili-readonly-browse.md'
            AppPackage      = 'tv.danmaku.bili'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'douyin' = [pscustomobject]@{
            Key             = 'douyin'
            Name            = '抖音公开推荐流只读浏览'
            TaskFile        = 'scripts\tasks\douyin-readonly-browse.md'
            AppPackage      = 'com.ss.android.ugc.aweme'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'taobao' = [pscustomobject]@{
            Key             = 'taobao'
            Name            = '淘宝订单物流只读核对'
            TaskFile        = 'scripts\tasks\taobao-order-readonly.md'
            AppPackage      = 'com.taobao.taobao'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'jd' = [pscustomobject]@{
            Key             = 'jd'
            Name            = '京东订单物流只读核对'
            TaskFile        = 'scripts\tasks\m0-5-jd-order.md'
            AppPackage      = 'com.jingdong.app.mall'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
        'wechat' = [pscustomobject]@{
            Key             = 'wechat'
            Name            = '微信只读前置结构核对'
            TaskFile        = 'scripts\tasks\wechat-readonly-prepare.md'
            AppPackage      = 'com.tencent.mm'
            OpensUi         = $true
            Readonly        = $true
            SupportsKeyword = $false
            DefaultKeyword  = ''
        }
    }
}

function Get-DailyReadonlySuites {
    return [ordered]@{
        'morning'  = @('settings', 'weather', 'calendar', 'notifications')
        'social'   = @('xhs', 'bili', 'douyin')
        'builtin'  = @('settings', 'weather', 'recorder', 'browser', 'music', 'clock', 'calendar', 'gallery', 'calculator', 'filemanager', 'notes')
        'shopping' = @('taobao')
    }
}

function Stop-DailyBatchOwnedGatewayService {
    param(
        [string]$AdbCommand = 'adb',
        [int]$TimeoutSec = 3
    )

    $global:LASTEXITCODE = 0
    try {
        & $AdbCommand shell run-as dev.magina.gateway am stopservice --user 0 -n dev.magina.gateway/.GatewayService 2>&1 | Out-Null
    }
    catch {
    }
    $global:LASTEXITCODE = 0

    $deadline = [DateTime]::UtcNow.AddSeconds([Math]::Max(0, $TimeoutSec))
    $state = 'unknown'
    while ($true) {
        $state = Get-GatewayForegroundServiceState -AdbCommand $AdbCommand
        if ($state -ceq 'absent') { break }
        if ([DateTime]::UtcNow -ge $deadline) { break }
        Start-Sleep -Milliseconds 250
    }
    return [pscustomobject]@{
        Stopped    = ($state -ceq 'absent')
        FinalState = $state
    }
}

function ConvertFrom-DailyBootstrapResult {
    param(
        [AllowNull()][AllowEmptyString()][string]$BootText,
        [int]$ExitCode = 0
    )

    $bootObj = $null
    try {
        if (-not [string]::IsNullOrWhiteSpace($BootText)) {
            $bootObj = $BootText | ConvertFrom-Json -Depth 6
        }
    }
    catch {
        $bootObj = $null
    }

    $hasObj = ($null -ne $bootObj -and $bootObj -isnot [string] -and $bootObj -isnot [System.Array])
    $okProp = if ($hasObj) { $bootObj.PSObject.Properties['Ok'] } else { $null }
    $coldProp = if ($hasObj) { $bootObj.PSObject.Properties['ColdStarted'] } else { $null }
    $homeProp = if ($hasObj) { $bootObj.PSObject.Properties['ReturnedHome'] } else { $null }
    $statusProp = if ($hasObj) { $bootObj.PSObject.Properties['Status'] } else { $null }

    $hasOk = ($null -ne $okProp -and $null -ne $okProp.Value -and $okProp.Value -is [bool])
    $okVal = if ($hasOk) { [bool]$okProp.Value } else { $false }
    $coldVal = ($null -ne $coldProp -and $null -ne $coldProp.Value -and [bool]$coldProp.Value)
    $homeVal = ($null -ne $homeProp -and $null -ne $homeProp.Value -and [bool]$homeProp.Value)
    $statusVal = if ($null -ne $statusProp -and -not [string]::IsNullOrWhiteSpace([string]$statusProp.Value)) {
        [string]$statusProp.Value
    }
    elseif ($hasObj -and -not $hasOk) {
        'invalid-bootstrap-json'
    }
    else {
        "exit-$ExitCode"
    }

    return [pscustomobject]@{
        Ok           = ($ExitCode -eq 0 -and $hasOk -and $okVal)
        ColdStarted  = $coldVal
        ReturnedHome = $homeVal
        Status       = $statusVal
    }
}

function ConvertTo-DailyDesensitizedText {
    param(
        [AllowNull()][AllowEmptyString()][string]$Text,
        [int]$MaxLength = 0
    )

    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $clean = $Text.Replace("`r`n", "`n").Replace("`r", "`n")
    # 脱敏 Bearer 凭据与 32 位裸 hex token
    $clean = [regex]::Replace($clean, '(?i)\bBearer\s+[A-Za-z0-9._\-+/=]{8,}', 'Bearer <redacted>')
    $clean = [regex]::Replace($clean, '(?<![0-9A-Za-z_])[0-9a-fA-F]{32}(?![0-9A-Za-z_])', '<redacted-hex>')
    # 脱敏本机绝对路径（Windows 盘符路径与常见 Unix 用户目录）
    $clean = [regex]::Replace($clean, '(?i)(?<![A-Za-z0-9_])[A-Z]:\\[^\s"''<>|)\]]+', '<local-path>')
    $clean = [regex]::Replace($clean, '(?<![A-Za-z0-9_])/(?:Users|home)/[^\s"''<>|)\]]+', '<local-path>')
    # 脱敏手机号与短信验证码
    $clean = [regex]::Replace($clean, '(?<!\d)1[3-9]\d{9}(?!\d)', '1**********')
    $clean = [regex]::Replace($clean, '(验证码[^\d]{0,6})\d{4,8}', '$1******')
    $clean = $clean.Trim()
    if ($MaxLength -gt 0 -and $clean.Length -gt $MaxLength) {
        $clean = $clean.Substring(0, $MaxLength).TrimEnd() + '...(truncated)'
    }
    return $clean
}

function Resolve-DailyReadonlyTaskPlan {
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$Suite = '',
        [string[]]$Tasks = @()
    )

    $registry = Get-DailyReadonlyRegistry
    $suites = Get-DailyReadonlySuites

    $hasSuite = -not [string]::IsNullOrWhiteSpace($Suite)
    $rawTasks = [Collections.Generic.List[string]]::new()
    foreach ($entry in @($Tasks)) {
        if ($null -eq $entry) { continue }
        foreach ($piece in ($entry -split ',')) {
            $trimmed = $piece.Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
                $rawTasks.Add($trimmed)
            }
        }
    }
    $hasTasks = ($rawTasks.Count -gt 0)

    if ($hasSuite -and $hasTasks) {
        throw '不能同时指定 -Suite 与 -Tasks，请二选一。'
    }
    if (-not $hasSuite -and -not $hasTasks) {
        throw '必须指定 -Suite（morning/social/builtin/shopping）或 -Tasks（只读任务键列表）之一。'
    }

    $requestedKeys = [Collections.Generic.List[string]]::new()
    $mode = ''
    $tag = ''
    if ($hasSuite) {
        $suiteKey = $Suite.Trim().ToLowerInvariant()
        if (-not $suites.Contains($suiteKey)) {
            throw "未知套餐 -Suite：$Suite（允许值：$((@($suites.Keys) -join ', '))）"
        }
        $mode = "suite:$suiteKey"
        $tag = $suiteKey
        foreach ($k in $suites[$suiteKey]) { $requestedKeys.Add([string]$k) }
    }
    else {
        $mode = 'custom'
        foreach ($k in $rawTasks) { $requestedKeys.Add($k) }
    }

    $allowedKeys = (@($registry.Keys) -join ', ')
    $resolvedItems = [Collections.Generic.List[object]]::new()
    foreach ($rawKey in $requestedKeys) {
        $key = $rawKey.Trim().ToLowerInvariant()
        if (-not $registry.Contains($key)) {
            throw "拒绝非白名单/写操作任务：'$rawKey'（仅允许只读白名单任务键：$allowedKeys）"
        }
        $spec = $registry[$key]
        if (-not [bool]$spec.Readonly) {
            throw "任务 '$key' 未标记为纯只读，拒绝调度。"
        }
        $fullTaskPath = Join-Path $RepoRoot $spec.TaskFile
        if (-not (Test-Path -LiteralPath $fullTaskPath -PathType Leaf)) {
            throw "白名单任务卡文件不存在：$($spec.TaskFile)"
        }
        $resolvedItems.Add([pscustomobject]@{
            Key             = $spec.Key
            Name            = $spec.Name
            TaskFile        = $spec.TaskFile
            FullTaskPath    = $fullTaskPath
            AppPackage      = $spec.AppPackage
            OpensUi         = [bool]$spec.OpensUi
            Readonly        = [bool]$spec.Readonly
            SupportsKeyword = [bool]$spec.SupportsKeyword
            DefaultKeyword  = [string]$spec.DefaultKeyword
        })
    }

    if ([string]::IsNullOrWhiteSpace($tag)) {
        $keysOnly = @($resolvedItems | ForEach-Object { $_.Key })
        $rawTag = if ($keysOnly.Count -le 3) {
            $keysOnly -join '-'
        }
        else {
            "custom-$($keysOnly.Count)tasks"
        }
        $tag = [regex]::Replace($rawTag, '[^A-Za-z0-9._-]', '-')
        if ($tag.Length -gt 40) { $tag = $tag.Substring(0, 40).TrimEnd('-') }
    }

    return [pscustomobject]@{
        Mode  = $mode
        Tag   = $tag
        Items = @($resolvedItems.ToArray())
    }
}

function New-DailyParameterizedTaskFile {
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$TempDir,
        [Parameter(Mandatory)][string]$TaskKey,
        [Parameter(Mandatory)][string]$DefaultKeyword,
        [Parameter(Mandatory)][string]$Keyword
    )

    if ($Keyword -match '[\r\n\0]') {
        throw '-Keyword 不得包含换行或控制字符。'
    }
    $trimmed = $Keyword.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        throw '-Keyword 不能为空白。'
    }
    if ($trimmed.Length -gt 60) {
        throw "-Keyword 过长（最多 60 字符，当前 $($trimmed.Length)）。"
    }

    New-Item -ItemType Directory -Force -Path $TempDir | Out-Null
    $content = [IO.File]::ReadAllText($SourcePath, [Text.UTF8Encoding]::new($false, $true))
    $defaultJsonLiteral = ($DefaultKeyword | ConvertTo-Json)
    $targetJsonLiteral = ($trimmed | ConvertTo-Json)
    $defaultEncoded = [Uri]::EscapeDataString($DefaultKeyword)
    $targetEncoded = [Uri]::EscapeDataString($trimmed)

    $updated = $content.Replace('"keyword": ' + $defaultJsonLiteral, '"keyword": ' + $targetJsonLiteral)
    $updated = $updated.Replace('"keyword":' + $defaultJsonLiteral, '"keyword":' + $targetJsonLiteral)
    $updated = $updated.Replace($defaultEncoded, $targetEncoded)
    $updated = $updated.Replace($DefaultKeyword, $trimmed)

    $tempPath = Join-Path $TempDir ("daily-task-{0}-{1}.md" -f [guid]::NewGuid().ToString('N'), $TaskKey)
    [IO.File]::WriteAllText($tempPath, $updated, [Text.UTF8Encoding]::new($false))
    return $tempPath
}

function Read-DailyLedgerRows {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @()
    }
    return @(Import-Csv -LiteralPath $Path -Encoding utf8)
}

function Get-DailyRowProp {
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][string]$Name
    )
    $prop = $Row.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return '' }
    return [string]$prop.Value
}

function Try-ParseDailyInt64 {
    param([AllowNull()][AllowEmptyString()][string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
    $val = [int64]0
    if ([int64]::TryParse($Raw.Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$val)) {
        return $val
    }
    return $null
}

function Get-DailyDispatchObservation {
    param([AllowEmptyCollection()][string[]]$Lines)

    if ($null -eq $Lines -or $Lines.Count -eq 0) { return '' }
    $collected = [Collections.Generic.List[string]]::new()
    $capturing = $false
    foreach ($line in $Lines) {
        $text = [string]$line
        if (-not $capturing) {
            if ($text -match '^\s*[*_`]{0,3}(?:关键观察|待处理前置条件)[：:]\s*(.*)$') {
                $capturing = $true
                $first = $Matches[1].Trim()
                if (-not [string]::IsNullOrWhiteSpace($first)) { $collected.Add($first) }
                continue
            }
            if ($text -match '^\s*预检失败[：:]\s*(.+)$') {
                $collected.Add($Matches[1].Trim())
                break
            }
        }
        else {
            if ($text -match '^\s*[*_`]{0,3}(?:新坑|剩余步骤|屏幕现状)[：:]' -or
                $text -match '^(?:note|fail_reason|trace|health_snapshot):' -or
                $text -match '^>>>' -or
                $text -match '^─{3,}') {
                break
            }
            $trimmedLine = $text.Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmedLine)) {
                $collected.Add($trimmedLine)
            }
        }
    }
    if ($collected.Count -eq 0) { return '' }
    return (ConvertTo-DailyDesensitizedText -Text ($collected -join "`n") -MaxLength 600)
}

function Get-DailyShortCircuitReasonFromOutcome {
    param(
        [AllowEmptyString()][string]$Result,
        [AllowEmptyString()][string]$FailReason,
        [AllowEmptyString()][string]$DispatchText,
        [int]$ExitCode = 0
    )

    $reason = if ([string]::IsNullOrWhiteSpace($FailReason)) { '' } else { $FailReason.Trim().ToLowerInvariant() }
    if ($reason -in @('safety-denied', 'perm-missing')) {
        return $reason
    }
    if ($Result -in @('success', 'paused', 'dry-run') -and $ExitCode -eq 0) {
        return ''
    }
    if (-not [string]::IsNullOrWhiteSpace($DispatchText)) {
        if ($DispatchText -match '(?m)^fail_reason:\s*(safety-denied|perm-missing)\b') {
            return $Matches[1].ToLowerInvariant()
        }
        if ($DispatchText -match '(?<![A-Z0-9_])E_PERM_MISSING(?![A-Z0-9_])') {
            return 'perm-missing'
        }
        if ($DispatchText -match '(?<![A-Z0-9_])E_BLOCKED(?![A-Z0-9_])' -and
            $DispatchText -notmatch 'test-control') {
            return 'safety-denied'
        }
    }
    return ''
}

function Format-DailyMarkdownCell {
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return '-' }
    $clean = ConvertTo-DailyDesensitizedText -Text $Value
    $clean = ($clean -replace "[\r\n]+", ' ').Replace('|', '\|')
    return $clean
}

function Build-DailyMarkdownSummary {
    param(
        [Parameter(Mandatory)][string]$RunStamp,
        [Parameter(Mandatory)][string]$StartedAtIso,
        [Parameter(Mandatory)][string]$Mode,
        [Parameter(Mandatory)][string]$Tag,
        [AllowEmptyString()][string]$Keyword,
        [Parameter(Mandatory)][int]$TimeoutMin,
        [Parameter(Mandatory)][bool]$ReturnHomeBetweenTasks,
        [Parameter(Mandatory)][bool]$FailFast,
        [AllowEmptyString()][string]$ShortCircuitReason,
        [Parameter(Mandatory)][object[]]$Results,
        [string]$BatchId = '',
        [string]$GatewayLifecycle = ''
    )

    $resolvedBatchId = if ([string]::IsNullOrWhiteSpace($BatchId)) { "daily-$RunStamp-$Tag" } else { $BatchId }
    $resolvedLifecycle = if ([string]::IsNullOrWhiteSpace($GatewayLifecycle)) { 'unknown' } else { $GatewayLifecycle }

    $total = $Results.Count
    $cntSuccess = @($Results | Where-Object { $_.Result -ceq 'success' }).Count
    $cntPaused = @($Results | Where-Object { $_.Result -ceq 'paused' }).Count
    $cntSkipped = @($Results | Where-Object { $_.Result -ceq 'skipped' }).Count
    $cntNotExecuted = @($Results | Where-Object { $_.Result -ceq 'not_executed' }).Count
    $cntFail = $total - $cntSuccess - $cntPaused - $cntSkipped - $cntNotExecuted
    $totalDur = [int64]0
    $totalInTok = [int64]0
    $totalOutTok = [int64]0
    foreach ($r in $Results) {
        if ($null -ne $r.DurS) { $totalDur += [int64]$r.DurS }
        if ($null -ne $r.InTok) { $totalInTok += [int64]$r.InTok }
        if ($null -ne $r.OutTok) { $totalOutTok += [int64]$r.OutTok }
    }

    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("# 日常只读任务简报（$Tag）")
    $lines.Add('')
    $lines.Add("- 批次 ID：``$resolvedBatchId``（运行批次：``$RunStamp`` · 开始时间：``$StartedAtIso``）")
    $lines.Add("- 调度模式：``$Mode``（默认套餐仅覆盖已实测稳定项；候选项仍可通过显式 ``-Tasks`` 调度）")
    $lines.Add("- 网关生命周期：``$resolvedLifecycle``")
    if (-not [string]::IsNullOrWhiteSpace($Keyword)) {
        $safeKw = ConvertTo-DailyDesensitizedText -Text $Keyword -MaxLength 60
        $lines.Add("- 搜索关键词：``$safeKw``")
    }
    $lines.Add("- 编排参数：``timeout_min=$TimeoutMin`` · ``return_home_between_tasks=$ReturnHomeBetweenTasks`` · ``fail_fast=$FailFast`` · ``retry=never``")
    $lines.Add("- 执行汇总：总计 **$total**（成功 **$cntSuccess** · 暂停 **$cntPaused** · 失败 **$cntFail** · 跳过 **$cntSkipped** · 未执行 **$cntNotExecuted**），累计耗时 **${totalDur}s**，Token ``in=$totalInTok / out=$totalOutTok``")
    if (-not [string]::IsNullOrWhiteSpace($ShortCircuitReason)) {
        $safeAbort = ConvertTo-DailyDesensitizedText -Text $ShortCircuitReason
        $lines.Add("- 短路终止：``$safeAbort``")
    }
    $lines.Add('')
    $lines.Add('## 总览表')
    $lines.Add('')
    $lines.Add('| # | 任务键 | 名称 | 结果 | 失败归因 | 耗时(s) | 轮次 | in_tok | out_tok | 回桌面 | trace |')
    $lines.Add('|---|---|---|---|---|---|---|---|---|---|---|')
    foreach ($r in $Results) {
        $durCell = if ($null -ne $r.DurS) { [string]$r.DurS } else { '-' }
        $turnsCell = if ($null -ne $r.Turns) { [string]$r.Turns } else { '-' }
        $inCell = if ($null -ne $r.InTok) { [string]$r.InTok } else { '-' }
        $outCell = if ($null -ne $r.OutTok) { [string]$r.OutTok } else { '-' }
        $homeCell = if ($r.BootstrapInvoked) {
            if ($r.ReturnedHome) { 'yes' } else { "fail($($r.BootstrapStatus))" }
        }
        else { '-' }
        $traceBase = if ([string]::IsNullOrWhiteSpace($r.TraceFile)) { '-' } else { [IO.Path]::GetFileName($r.TraceFile) }
        $lines.Add("| $($r.Index) | ``$($r.Key)`` | $(Format-DailyMarkdownCell $r.Name) | ``$($r.Result)`` | $(Format-DailyMarkdownCell $r.FailReason) | $durCell | $turnsCell | $inCell | $outCell | $homeCell | $(Format-DailyMarkdownCell $traceBase) |")
    }
    $lines.Add('')
    $lines.Add('## 脱敏关键观察')
    $lines.Add('')
    foreach ($r in $Results) {
        $lines.Add("### $($r.Index). $($r.Key)（$($r.Name) · $($r.Result)）")
        if (-not [string]::IsNullOrWhiteSpace($r.FailReason)) {
            $lines.Add("- 失败归因：``$(Format-DailyMarkdownCell $r.FailReason)``")
        }
        if (-not [string]::IsNullOrWhiteSpace($r.Note)) {
            $lines.Add("- 备注：$(Format-DailyMarkdownCell $r.Note)")
        }
        if (-not [string]::IsNullOrWhiteSpace($r.Observation)) {
            foreach ($obsLine in ($r.Observation -split "`n")) {
                $lines.Add("  > $obsLine")
            }
        }
        elseif ($r.Result -ceq 'skipped') {
            $lines.Add('- 摘要：未派单（已被前序短路规则跳过）。')
        }
        elseif ($r.Result -ceq 'not_executed') {
            $lines.Add('- 摘要：未执行（批次前置预热失败，未进入派单）。')
        }
        else {
            $lines.Add('- 摘要：无附加观察文本。')
        }
        $lines.Add('')
    }

    return ($lines -join "`n")
}

function Invoke-DailyReadonlyOrchestration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [ValidateSet('', 'morning', 'social', 'builtin', 'shopping')]
        [string]$Suite = '',
        [string[]]$Tasks = @(),
        [string]$Keyword = '',
        [ValidateRange(1, 60)]
        [int]$TimeoutMin = 5,
        [bool]$ReturnHomeBetweenTasks = $true,
        [bool]$ManageGatewayLifecycle = $true,
        [string]$AdbCommand = 'adb',
        [string]$BatchLockPath = '',
        [switch]$FailFast,
        [switch]$DryRun,
        [string]$Model = '',
        [string]$DispatchScriptPath = '',
        [string]$BootstrapScriptPath = '',
        [string]$LedgerPath = '',
        [string]$SummaryDir = ''
    )

    $pwshPath = (Get-Process -Id $PID).Path
    $resolvedDispatch = if ([string]::IsNullOrWhiteSpace($DispatchScriptPath)) {
        Join-Path $RepoRoot 'scripts\dispatch.ps1'
    }
    else { $DispatchScriptPath }
    $resolvedBootstrap = if ([string]::IsNullOrWhiteSpace($BootstrapScriptPath)) {
        Join-Path $RepoRoot 'scripts\bootstrap-gateway.ps1'
    }
    else { $BootstrapScriptPath }
    $resolvedLedger = if ([string]::IsNullOrWhiteSpace($LedgerPath)) {
        Join-Path $RepoRoot 'docs\runs\ledger.csv'
    }
    else { $LedgerPath }
    $resolvedSummaryDir = if ([string]::IsNullOrWhiteSpace($SummaryDir)) {
        Join-Path $RepoRoot 'docs\runs\traces'
    }
    else { $SummaryDir }

    if (-not (Test-Path -LiteralPath $resolvedDispatch -PathType Leaf)) {
        throw "派单脚本不存在：$resolvedDispatch"
    }
    if (-not $DryRun -and ($ReturnHomeBetweenTasks -or $ManageGatewayLifecycle) -and -not (Test-Path -LiteralPath $resolvedBootstrap -PathType Leaf)) {
        throw "冷态起服/回桌面脚本不存在：$resolvedBootstrap"
    }

    $plan = Resolve-DailyReadonlyTaskPlan -RepoRoot $RepoRoot -Suite $Suite -Tasks $Tasks
    $runStamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $startedAtIso = Get-Date -Format 's'
    $batchId = "daily-$runStamp-$($plan.Tag)"
    $checksDir = Join-Path $RepoRoot '.checks'
    $resolvedLockPath = if ([string]::IsNullOrWhiteSpace($BatchLockPath)) {
        Join-Path $checksDir 'daily-readonly.lock'
    }
    else { $BatchLockPath }
    $tempFiles = [Collections.Generic.List[string]]::new()
    $results = [Collections.Generic.List[object]]::new()
    $shortCircuitReason = ''
    $shortCircuitFailReason = ''
    $lastUiAppPackage = ''
    $batchOwnedGatewayService = $false
    $gatewayLifecycle = if ($DryRun) { 'dry_run' } elseif (-not $ManageGatewayLifecycle) { 'managed_per_task' } else { 'pending' }
    $lockStream = $null

    # 统计重复键，保证同批自定义任务即使重名也有唯一 slug
    $keyCounts = @{}
    foreach ($item in $plan.Items) {
        if (-not $keyCounts.ContainsKey($item.Key)) { $keyCounts[$item.Key] = 0 }
        $keyCounts[$item.Key]++
    }

    if (-not $DryRun) {
        $lockDir = Split-Path -Parent $resolvedLockPath
        if (-not [string]::IsNullOrWhiteSpace($lockDir)) {
            New-Item -ItemType Directory -Force -Path $lockDir | Out-Null
        }
        try {
            $lockStream = [IO.File]::Open(
                $resolvedLockPath,
                [IO.FileMode]::OpenOrCreate,
                [IO.FileAccess]::ReadWrite,
                [IO.FileShare]::None
            )
        }
        catch {
            throw "已有另一个日常只读编排批次正在运行（锁文件：$resolvedLockPath）：$($_.Exception.Message)"
        }
    }

    try {
        $prewarmFailed = $false
        if (-not $DryRun -and $ManageGatewayLifecycle) {
            $bootArgs = @('-NoProfile', '-File', $resolvedBootstrap, '-Json')
            if ($ReturnHomeBetweenTasks) {
                $bootArgs += '-ReturnHome'
            }
            $global:LASTEXITCODE = 0
            $bootLines = @(& $pwshPath @bootArgs 2>&1 | ForEach-Object { "$_" })
            $bootExit = $LASTEXITCODE
            $bootText = ($bootLines -join "`n").Trim()
            $bootParsed = ConvertFrom-DailyBootstrapResult -BootText $bootText -ExitCode $bootExit
            if ($bootParsed.Ok) {
                if ($bootParsed.ColdStarted) {
                    $batchOwnedGatewayService = $true
                    $gatewayLifecycle = 'cold_started'
                    if ($bootParsed.ReturnedHome) {
                        $lastUiAppPackage = ''
                    }
                }
                else {
                    $batchOwnedGatewayService = $false
                    $gatewayLifecycle = 'borrowed_existing'
                }
            }
            else {
                $bootStatus = $bootParsed.Status
                $shortCircuitReason = "batch-bootstrap-failed:$bootStatus"
                $gatewayLifecycle = 'bootstrap_failed'
                $prewarmFailed = $true
                for ($i = 0; $i -lt $plan.Items.Count; $i++) {
                    $item = $plan.Items[$i]
                    $idx = $i + 1
                    $slugSuffix = if ($keyCounts[$item.Key] -gt 1) { "$runStamp-$idx" } else { $runStamp }
                    $slug = "m3-daily-$($item.Key)-$slugSuffix"
                    $results.Add([pscustomobject]@{
                        Index            = $idx
                        Key              = $item.Key
                        Name             = $item.Name
                        Slug             = $slug
                        Result           = 'not_executed'
                        FailReason       = 'batch-bootstrap-failed'
                        DurS             = $null
                        Turns            = $null
                        InTok            = $null
                        OutTok           = $null
                        CacheRead        = $null
                        TraceFile        = ''
                        Note             = "批次前置网关预热失败（$bootStatus）"
                        Observation      = ''
                        BootstrapInvoked = $false
                        ReturnedHome     = $false
                        BootstrapStatus  = ''
                        ExitCode         = $bootExit
                    })
                }
            }
        }

        for ($i = 0; (-not $prewarmFailed) -and ($i -lt $plan.Items.Count); $i++) {
            $item = $plan.Items[$i]
            $idx = $i + 1
            $slugSuffix = if ($keyCounts[$item.Key] -gt 1) { "$runStamp-$idx" } else { $runStamp }
            $slug = "m3-daily-$($item.Key)-$slugSuffix"

            if (-not [string]::IsNullOrWhiteSpace($shortCircuitReason)) {
                $results.Add([pscustomobject]@{
                    Index            = $idx
                    Key              = $item.Key
                    Name             = $item.Name
                    Slug             = $slug
                    Result           = 'skipped'
                    FailReason       = $shortCircuitFailReason
                    DurS             = $null
                    Turns            = $null
                    InTok            = $null
                    OutTok           = $null
                    CacheRead        = $null
                    TraceFile        = ''
                    Note             = "因前序任务短路跳过（$shortCircuitReason）"
                    Observation      = ''
                    BootstrapInvoked = $false
                    ReturnedHome     = $false
                    BootstrapStatus  = ''
                    ExitCode         = $null
                })
                continue
            }

            $bootstrapInvoked = $false
            $returnedHome = $false
            $bootstrapStatus = ''
            $needReturnHome = (
                $ReturnHomeBetweenTasks -and
                $item.OpensUi -and
                -not [string]::IsNullOrWhiteSpace($lastUiAppPackage) -and
                ($item.AppPackage -cne $lastUiAppPackage)
            )
            if ($needReturnHome) {
                if ($DryRun) {
                    $bootstrapStatus = 'dry-run-planned'
                }
                else {
                    $bootstrapInvoked = $true
                    $global:LASTEXITCODE = 0
                    $bootLines = @(& $pwshPath -NoProfile -File $resolvedBootstrap -ReturnHome -Json 2>&1 | ForEach-Object { "$_" })
                    $bootExit = $LASTEXITCODE
                    $bootText = ($bootLines -join "`n").Trim()
                    $bootParsed = ConvertFrom-DailyBootstrapResult -BootText $bootText -ExitCode $bootExit
                    if ($bootParsed.Ok) {
                        $returnedHome = $bootParsed.ReturnedHome
                        $bootstrapStatus = $bootParsed.Status
                        if ($returnedHome) { $lastUiAppPackage = '' }
                    }
                    else {
                        $bootstrapStatus = $bootParsed.Status
                        Write-Warning "切换至 $($item.Key) 前调用 bootstrap-gateway.ps1 -ReturnHome 失败（$bootstrapStatus）。"
                        if ($FailFast) {
                            $shortCircuitReason = "bootstrap-fail:$($item.Key)($bootstrapStatus)"
                            $shortCircuitFailReason = 'bootstrap-failed'
                            $results.Add([pscustomobject]@{
                                Index            = $idx
                                Key              = $item.Key
                                Name             = $item.Name
                                Slug             = $slug
                                Result           = 'skipped'
                                FailReason       = 'bootstrap-failed'
                                DurS             = $null
                                Turns            = $null
                                InTok            = $null
                                OutTok           = $null
                                CacheRead        = $null
                                TraceFile        = ''
                                Note             = "因前序回桌面失败且启用 -FailFast 跳过（$bootstrapStatus）"
                                Observation      = ''
                                BootstrapInvoked = $true
                                ReturnedHome     = $false
                                BootstrapStatus  = $bootstrapStatus
                                ExitCode         = $bootExit
                            })
                            continue
                        }
                    }
                }
            }

            $effectiveTaskFile = $item.FullTaskPath
            if ($item.SupportsKeyword -and -not [string]::IsNullOrWhiteSpace($Keyword)) {
                $effectiveTaskFile = New-DailyParameterizedTaskFile `
                    -SourcePath $item.FullTaskPath `
                    -TempDir $checksDir `
                    -TaskKey $item.Key `
                    -DefaultKeyword $item.DefaultKeyword `
                    -Keyword $Keyword
                $tempFiles.Add($effectiveTaskFile)
            }

            $dispatchScriptArgs = @(
                '-TaskFile', $effectiveTaskFile,
                '-Slug', $slug,
                '-TimeoutMin', "$TimeoutMin"
            )
            if (-not [string]::IsNullOrWhiteSpace($Model)) {
                $dispatchScriptArgs += @('-Model', $Model)
            }
            if ($DryRun) {
                $dispatchScriptArgs += '-DryRun'
            }

            $beforeRows = @(if (-not $DryRun) { Read-DailyLedgerRows -Path $resolvedLedger })
            $beforeCount = $beforeRows.Count

            # 严禁重试：每项只派单一次
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $global:LASTEXITCODE = 0
            $dispatchLines = @(& $pwshPath -NoProfile -File $resolvedDispatch @dispatchScriptArgs 2>&1 | ForEach-Object { "$_" })
            $dispatchExit = $LASTEXITCODE
            $sw.Stop()
            $dispatchText = ($dispatchLines -join "`n")

            if ($item.OpensUi) {
                $lastUiAppPackage = $item.AppPackage
            }

            $matchedRow = $null
            if (-not $DryRun) {
                [object[]]$afterRows = @(Read-DailyLedgerRows -Path $resolvedLedger)
                if ($afterRows.Count -gt $beforeCount) {
                    [object[]]$newRows = @($afterRows[$beforeCount..($afterRows.Count - 1)])
                    [object[]]$bySlug = @($newRows | Where-Object { (Get-DailyRowProp $_ 'slug') -ceq $slug })
                    $matchedRow = if ($bySlug.Count -gt 0) { $bySlug[$bySlug.Count - 1] } else { $newRows[$newRows.Count - 1] }
                }
            }

            $result = ''
            $failReason = ''
            $durS = $null
            $turns = $null
            $inTok = $null
            $outTok = $null
            $cacheRead = $null
            $traceFile = ''
            $note = ''

            if ($DryRun) {
                $result = if ($dispatchExit -eq 0) { 'dry-run' } else { 'fail' }
                $failReason = if ($dispatchExit -eq 0) { '' } else { "dry-run-exit-$dispatchExit" }
                $durS = [int64][Math]::Round($sw.Elapsed.TotalSeconds)
            }
            elseif ($null -ne $matchedRow) {
                $result = Get-DailyRowProp $matchedRow 'result'
                $failReason = Get-DailyRowProp $matchedRow 'fail_reason'
                $durS = Try-ParseDailyInt64 (Get-DailyRowProp $matchedRow 'dur_s')
                $turns = Try-ParseDailyInt64 (Get-DailyRowProp $matchedRow 'turns')
                $inTok = Try-ParseDailyInt64 (Get-DailyRowProp $matchedRow 'in_tok')
                $outTok = Try-ParseDailyInt64 (Get-DailyRowProp $matchedRow 'out_tok')
                $cacheRead = Try-ParseDailyInt64 (Get-DailyRowProp $matchedRow 'cache_read')
                $traceFile = Get-DailyRowProp $matchedRow 'trace_file'
                $note = ConvertTo-DailyDesensitizedText -Text (Get-DailyRowProp $matchedRow 'note') -MaxLength 240
            }
            else {
                if ($dispatchText -match '派单结果：([A-Za-z0-9_-]+)') {
                    $result = $Matches[1]
                }
                else {
                    $result = if ($dispatchExit -eq 0) { 'success' } else { 'fail' }
                }
                if ($dispatchText -match '(?m)^fail_reason:\s*([A-Za-z0-9_-]+)') {
                    $failReason = $Matches[1]
                }
                $durS = [int64][Math]::Round($sw.Elapsed.TotalSeconds)
                if ($dispatchText -match '(?m)^note:\s*(.+)$') {
                    $note = ConvertTo-DailyDesensitizedText -Text $Matches[1].Trim() -MaxLength 240
                }
            }

            $detectedHardStop = Get-DailyShortCircuitReasonFromOutcome -Result $result -FailReason $failReason -DispatchText $dispatchText -ExitCode $dispatchExit
            if ([string]::IsNullOrWhiteSpace($failReason) -and -not [string]::IsNullOrWhiteSpace($detectedHardStop)) {
                $failReason = $detectedHardStop
            }
            $observation = if ($DryRun) { '' } else { Get-DailyDispatchObservation -Lines $dispatchLines }

            $results.Add([pscustomobject]@{
                Index            = $idx
                Key              = $item.Key
                Name             = $item.Name
                Slug             = $slug
                Result           = $result
                FailReason       = $failReason
                DurS             = $durS
                Turns            = $turns
                InTok            = $inTok
                OutTok           = $outTok
                CacheRead        = $cacheRead
                TraceFile        = $traceFile
                Note             = $note
                Observation      = $observation
                BootstrapInvoked = $bootstrapInvoked
                ReturnedHome     = $returnedHome
                BootstrapStatus  = $bootstrapStatus
                ExitCode         = $dispatchExit
            })

            # 安全/权限终态无条件短路后续任务；其余失败仅在 -FailFast 时短路
            if (-not $DryRun -and -not [string]::IsNullOrWhiteSpace($detectedHardStop)) {
                $shortCircuitReason = "safety-short-circuit:$($item.Key)($detectedHardStop)"
                $shortCircuitFailReason = "short-circuited-by-$detectedHardStop"
            }
            elseif ($FailFast -and ($dispatchExit -ne 0 -or $result -notin @('success', 'paused', 'dry-run'))) {
                $reasonTag = if ([string]::IsNullOrWhiteSpace($failReason)) { $result } else { "$result/$failReason" }
                $shortCircuitReason = "fail-fast:$($item.Key)($reasonTag)"
                $shortCircuitFailReason = 'fail-fast-skipped'
            }
        }
    }
    finally {
        if ($batchOwnedGatewayService) {
            try {
                $stopRes = Stop-DailyBatchOwnedGatewayService -AdbCommand $AdbCommand
                $batchOwnedGatewayService = $false
                if ($stopRes.Stopped) {
                    $gatewayLifecycle = 'cold_started_and_stopped'
                }
                else {
                    $gatewayLifecycle = 'cold_started_stop_unverified'
                    Write-Warning "批次冷态起服的 GatewayService 停止后未能验证为 absent（当前状态：$($stopRes.FinalState)）。"
                }
            }
            catch {
                $batchOwnedGatewayService = $false
                $gatewayLifecycle = 'cold_started_stop_unverified'
                Write-Warning "批次清理 GatewayService 失败：$($_.Exception.Message)"
            }
        }
        try {
            foreach ($tmp in $tempFiles) {
                if (-not [string]::IsNullOrWhiteSpace($tmp) -and (Test-Path -LiteralPath $tmp -PathType Leaf)) {
                    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                }
            }
        }
        catch {
        }
        try {
            if ($null -ne $lockStream) {
                $lockStream.Dispose()
            }
        }
        catch {
        }
        finally {
            $lockStream = $null
        }
    }

    $summaryPath = ''
    $summaryFileName = "daily-$runStamp-$($plan.Tag).md"
    if (-not $DryRun) {
        New-Item -ItemType Directory -Force -Path $resolvedSummaryDir | Out-Null
        $summaryPath = Join-Path $resolvedSummaryDir $summaryFileName
        $markdown = Build-DailyMarkdownSummary `
            -RunStamp $runStamp `
            -StartedAtIso $startedAtIso `
            -Mode $plan.Mode `
            -Tag $plan.Tag `
            -Keyword $Keyword `
            -TimeoutMin $TimeoutMin `
            -ReturnHomeBetweenTasks $ReturnHomeBetweenTasks `
            -FailFast:([bool]$FailFast) `
            -ShortCircuitReason $shortCircuitReason `
            -Results $results.ToArray() `
            -BatchId $batchId `
            -GatewayLifecycle $gatewayLifecycle
        [IO.File]::WriteAllText($summaryPath, $markdown + "`n", [Text.UTF8Encoding]::new($false))
    }

    $failedItems = @($results | Where-Object { $_.Result -notin @('success', 'paused', 'dry-run', 'skipped') })
    $ok = ($failedItems.Count -eq 0 -and [string]::IsNullOrWhiteSpace($shortCircuitReason))

    return [pscustomobject]@{
        Ok                 = $ok
        BatchId            = $batchId
        RunStamp           = $runStamp
        Mode               = $plan.Mode
        Tag                = $plan.Tag
        DryRun             = [bool]$DryRun
        GatewayLifecycle   = $gatewayLifecycle
        ShortCircuitReason = $shortCircuitReason
        SummaryFileName    = $summaryFileName
        SummaryPath        = $summaryPath
        Results            = $results.ToArray()
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $run = Invoke-DailyReadonlyOrchestration `
        -RepoRoot $repoRoot `
        -Suite $Suite `
        -Tasks $Tasks `
        -Keyword $Keyword `
        -TimeoutMin $TimeoutMin `
        -ReturnHomeBetweenTasks $ReturnHomeBetweenTasks `
        -ManageGatewayLifecycle $ManageGatewayLifecycle `
        -AdbCommand $AdbCommand `
        -BatchLockPath $BatchLockPath `
        -FailFast:$FailFast `
        -DryRun:$DryRun `
        -Model $Model `
        -DispatchScriptPath $DispatchScriptPath `
        -BootstrapScriptPath $BootstrapScriptPath `
        -LedgerPath $LedgerPath `
        -SummaryDir $SummaryDir

    $headerTag = if ($run.DryRun) { '日常只读编排（DryRun）' } else { '日常只读编排汇总' }
    Write-Host ("{0}：mode={1}, tag={2}, total={3}" -f $headerTag, $run.Mode, $run.Tag, $run.Results.Count) -ForegroundColor Cyan
    $run.Results |
        Select-Object Index, Key, Result, FailReason, DurS, Turns, InTok, OutTok, ReturnedHome |
        Format-Table -AutoSize
    if (-not [string]::IsNullOrWhiteSpace($run.ShortCircuitReason)) {
        Write-Host ("短路原因：{0}" -f $run.ShortCircuitReason) -ForegroundColor Yellow
    }
    if ($run.DryRun) {
        Write-Host ("[DryRun] 跳过写入简报（目标文件名：{0}）" -f $run.SummaryFileName) -ForegroundColor DarkGray
    }
    else {
        Write-Host ("简报已写入：{0}" -f $run.SummaryFileName) -ForegroundColor Green
    }

    if ($run.Ok) { exit 0 } else { exit 1 }
}
