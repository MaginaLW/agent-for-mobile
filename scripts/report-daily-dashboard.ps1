#Requires -Version 7.5
<#
日常只读健康与额度仪表盘（纯只读）。

点源复用 scripts/report-ledger.ps1 的 Get-LedgerReportData，并扫描 TracesDir 下的
daily-*.json（schema_version=1）聚合批次健康与单次派单尝试统计，严格分离 batches 与 attempts。
用法：
  scripts/report-daily-dashboard.ps1
  scripts/report-daily-dashboard.ps1 -Days 14
  scripts/report-daily-dashboard.ps1 -Since 2026-11-29 -Json
  scripts/report-daily-dashboard.ps1 -Days 7 -OutputPath .checks/dashboard.md
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 365)][int]$Days = 7,
    [string]$Since = '',
    [string]$Brain = 'codex',
    [string]$LedgerPath = '',
    [string]$TracesDir = '',
    [switch]$Json,
    [string]$OutputPath = '',
    [Nullable[DateTime]]$ReferenceDate = $null
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

# 在点源 report-ledger.ps1 前先保存本脚本入参，避免同名 param 默认值覆盖
$_cliIsDirect = ($MyInvocation.InvocationName -ne '.')
$_cliBoundDays = $PSBoundParameters.ContainsKey('Days')
$_cliDays = $Days
$_cliSince = $Since
$_cliBrain = $Brain
$_cliLedgerPath = $LedgerPath
$_cliTracesDir = $TracesDir
$_cliJson = [bool]$Json
$_cliOutputPath = $OutputPath
$_cliReferenceDate = $ReferenceDate

if (-not (Get-Command Get-LedgerReportData -CommandType Function -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'report-ledger.ps1')
}
if (-not (Get-Command ConvertTo-DailyDesensitizedText -CommandType Function -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'lib\daily-readonly-summary.ps1')
}

function Get-DashboardSafeInt64 {
    param(
        [Parameter(Mandatory)][object]$Object,
        [Parameter(Mandatory)][string]$PropertyName,
        [int64]$Default = 0
    )
    $prop = $Object.PSObject.Properties[$PropertyName]
    if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
    $val = [int64]0
    if ([int64]::TryParse([string]$prop.Value, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$val)) {
        return $val
    }
    return $Default
}

function Get-DashboardBatchDate {
    param(
        [Parameter(Mandatory)][object]$BatchObj,
        [Parameter(Mandatory)][string]$FileName
    )
    $startedProp = $BatchObj.PSObject.Properties['started_at']
    if ($null -ne $startedProp -and -not [string]::IsNullOrWhiteSpace([string]$startedProp.Value)) {
        $s = ([string]$startedProp.Value).Trim()
        if ($s -match '^(\d{4}-\d{2}-\d{2})') {
            return $Matches[1]
        }
    }
    $stampProp = $BatchObj.PSObject.Properties['run_stamp']
    if ($null -ne $stampProp -and -not [string]::IsNullOrWhiteSpace([string]$stampProp.Value)) {
        $rs = ([string]$stampProp.Value).Trim()
        if ($rs -match '^(\d{4})(\d{2})(\d{2})(?:-|$)') {
            return ("{0}-{1}-{2}" -f $Matches[1], $Matches[2], $Matches[3])
        }
    }
    if ($FileName -match '^daily-(\d{4})(\d{2})(\d{2})-') {
        return ("{0}-{1}-{2}" -f $Matches[1], $Matches[2], $Matches[3])
    }
    return ''
}

function Get-DailyDashboardData {
    [CmdletBinding()]
    param(
        [ValidateRange(1, 365)][int]$Days = 7,
        [string]$Since = '',
        [string]$Brain = 'codex',
        [string]$LedgerPath = '',
        [string]$TracesDir = '',
        [Nullable[DateTime]]$ReferenceDate = $null
    )

    if ($PSBoundParameters.ContainsKey('Days') -and -not [string]::IsNullOrWhiteSpace($Since)) {
        throw '不能同时指定 -Days 与 -Since，请二选一。'
    }

    $refDate = if ($null -ne $ReferenceDate) { [DateTime]$ReferenceDate } else { [DateTime]::Now }
    $hasSince = -not [string]::IsNullOrWhiteSpace($Since)
    $windowSince = ''
    $windowDays = $Days

    if ($hasSince) {
        $sinceTrimmed = $Since.Trim()
        if ($sinceTrimmed -notmatch '^\d{4}-\d{2}-\d{2}$') {
            throw "Since 日期格式须为 YYYY-MM-DD：$Since"
        }
        $sinceDt = [DateTime]::MinValue
        if (-not [DateTime]::TryParseExact(
                $sinceTrimmed,
                'yyyy-MM-dd',
                [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::None,
                [ref]$sinceDt)) {
            throw "Since 日期无效：$Since"
        }
        $windowSince = $sinceTrimmed
        $diffDays = [int][Math]::Floor(($refDate.Date - $sinceDt.Date).TotalDays) + 1
        $windowDays = if ($diffDays -gt 0) { $diffDays } else { 0 }
    }
    else {
        $windowSince = $refDate.Date.AddDays(-($Days - 1)).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        $windowDays = $Days
    }

    $repoRoot = Split-Path $PSScriptRoot -Parent
    $resolvedLedger = if ([string]::IsNullOrWhiteSpace($LedgerPath)) {
        Join-Path $repoRoot 'docs\runs\ledger.csv'
    }
    else { $LedgerPath }
    $resolvedTracesDir = if ([string]::IsNullOrWhiteSpace($TracesDir)) {
        Join-Path $repoRoot 'docs\runs\traces'
    }
    else { $TracesDir }

    if (Test-Path -LiteralPath $resolvedLedger -PathType Leaf) {
        if ($hasSince) {
            $ledgerData = Get-LedgerReportData -Path $resolvedLedger -SinceDate $windowSince -BrainFilter $Brain -Period 'daily' -ReferenceDate $refDate
        }
        else {
            $ledgerData = Get-LedgerReportData -Path $resolvedLedger -RecentDays $Days -BrainFilter $Brain -Period 'daily' -ReferenceDate $refDate
        }
    }
    else {
        $ledgerData = [pscustomobject]@{
            since            = $windowSince
            recent_days      = if ($hasSince) { 0 } else { $Days }
            brain            = $Brain
            total_rows       = 0
            matched_rows     = 0
            overall          = (Get-LedgerGroupStats -Name 'overall' -Rows @())
            categories       = @()
            macro_breakdown  = @()
            stage_breakdown  = @()
            period_breakdown = @()
            fail_reasons     = @()
        }
    }

    $validBatches = [Collections.Generic.List[object]]::new()
    $malformedFiles = [Collections.Generic.List[string]]::new()

    if (Test-Path -LiteralPath $resolvedTracesDir -PathType Container) {
        $jsonFiles = @(Get-ChildItem -LiteralPath $resolvedTracesDir -Filter 'daily-*.json' -File | Sort-Object Name)
        foreach ($file in $jsonFiles) {
            $baseName = [IO.Path]::GetFileName($file.FullName)
            # 若文件名已明确早于窗口起始日则跳过
            if ($baseName -match '^daily-(\d{4})(\d{2})(\d{2})-') {
                $nameDate = "{0}-{1}-{2}" -f $Matches[1], $Matches[2], $Matches[3]
                if ($nameDate -lt $windowSince) { continue }
            }

            $parsed = $null
            try {
                $rawText = [IO.File]::ReadAllText($file.FullName, [Text.UTF8Encoding]::new($false, $true))
                if ([string]::IsNullOrWhiteSpace($rawText)) { throw 'empty json' }
                $parsed = $rawText | ConvertFrom-Json -Depth 10
            }
            catch {
                $malformedFiles.Add($baseName)
                continue
            }

            $isObj = ($null -ne $parsed -and $parsed -isnot [string] -and $parsed -isnot [System.Array])
            $verProp = if ($isObj) { $parsed.PSObject.Properties['schema_version'] } else { $null }
            $verNum = 0
            $validVer = ($null -ne $verProp -and $null -ne $verProp.Value -and [int]::TryParse([string]$verProp.Value, [ref]$verNum) -and $verNum -eq 1)
            $totalsProp = if ($isObj) { $parsed.PSObject.Properties['totals'] } else { $null }
            $hasTotals = ($null -ne $totalsProp -and $null -ne $totalsProp.Value -and $totalsProp.Value -isnot [string] -and $totalsProp.Value -isnot [System.Array])
            $batchIdProp = if ($isObj) { $parsed.PSObject.Properties['batch_id'] } else { $null }
            $hasBatchId = ($null -ne $batchIdProp -and -not [string]::IsNullOrWhiteSpace([string]$batchIdProp.Value))
            if (-not $validVer -or -not $hasTotals -or -not $hasBatchId) {
                $malformedFiles.Add($baseName)
                continue
            }

            $batchDate = Get-DashboardBatchDate -BatchObj $parsed -FileName $baseName
            if ([string]::IsNullOrWhiteSpace($batchDate)) {
                $malformedFiles.Add($baseName)
                continue
            }
            if ($batchDate -lt $windowSince) { continue }

            $t = $parsed.totals
            $okProp = $parsed.PSObject.Properties['ok']
            $isOk = ($null -ne $okProp -and [bool]$okProp.Value)
            $scProp = $parsed.PSObject.Properties['short_circuit_reason']
            $scReason = if ($null -ne $scProp -and $null -ne $scProp.Value) { ConvertTo-DailyDesensitizedText -Text ([string]$scProp.Value) } else { '' }
            $startedProp = $parsed.PSObject.Properties['started_at']
            $startedAt = if ($null -ne $startedProp -and $null -ne $startedProp.Value) { [string]$startedProp.Value } else { $batchDate }
            $stampProp = $parsed.PSObject.Properties['run_stamp']
            $runStamp = if ($null -ne $stampProp -and $null -ne $stampProp.Value) { [string]$stampProp.Value } else { '' }
            $modeProp = $parsed.PSObject.Properties['mode']
            $modeVal = if ($null -ne $modeProp -and $null -ne $modeProp.Value) { ConvertTo-DailyDesensitizedText -Text ([string]$modeProp.Value) } else { '' }
            $tagProp = $parsed.PSObject.Properties['tag']
            $tagVal = if ($null -ne $tagProp -and $null -ne $tagProp.Value) { ConvertTo-DailyDesensitizedText -Text ([string]$tagProp.Value) } else { '' }
            $lcProp = $parsed.PSObject.Properties['gateway_lifecycle']
            $lcVal = if ($null -ne $lcProp -and $null -ne $lcProp.Value) { ConvertTo-DailyDesensitizedText -Text ([string]$lcProp.Value) } else { 'unknown' }
            $smProp = $parsed.PSObject.Properties['session_mode']
            $smVal = if ($null -ne $smProp -and -not [string]::IsNullOrWhiteSpace([string]$smProp.Value)) { ConvertTo-DailyDesensitizedText -Text ([string]$smProp.Value) } else { 'per-task' }

            $plannedVal = Get-DashboardSafeInt64 $t 'planned'
            $executedVal = Get-DashboardSafeInt64 $t 'executed'
            $dispProp = $t.PSObject.Properties['dispatch_count']
            $dispatchCountVal = if ($null -ne $dispProp -and $null -ne $dispProp.Value) { Get-DashboardSafeInt64 $t 'dispatch_count' } else { $executedVal }
            $uncachedProp = $t.PSObject.Properties['total_uncached_in_tok']
            $uncachedInVal = if ($null -ne $uncachedProp -and $null -ne $uncachedProp.Value) { Get-DashboardSafeInt64 $t 'total_uncached_in_tok' } else { $null }

            $validBatches.Add([pscustomobject]@{
                batch_id              = (ConvertTo-DailyDesensitizedText -Text ([string]$batchIdProp.Value))
                run_stamp             = $runStamp
                started_at            = $startedAt
                mode                  = $modeVal
                tag                   = $tagVal
                session_mode          = $smVal
                ok                    = $isOk
                gateway_lifecycle     = $lcVal
                short_circuit_reason  = $scReason
                planned               = $plannedVal
                executed              = $executedVal
                dispatch_count        = $dispatchCountVal
                success               = (Get-DashboardSafeInt64 $t 'success')
                fail                  = (Get-DashboardSafeInt64 $t 'fail')
                paused                = (Get-DashboardSafeInt64 $t 'paused')
                skipped               = (Get-DashboardSafeInt64 $t 'skipped')
                not_executed          = (Get-DashboardSafeInt64 $t 'not_executed')
                total_dur_s           = (Get-DashboardSafeInt64 $t 'total_dur_s')
                total_in_tok          = (Get-DashboardSafeInt64 $t 'total_in_tok')
                total_uncached_in_tok = $uncachedInVal
                total_out_tok         = (Get-DashboardSafeInt64 $t 'total_out_tok')
            })
        }
    }

    $totalBatches = $validBatches.Count
    $okBatches = @($validBatches | Where-Object { $_.ok }).Count
    $failedBatches = $totalBatches - $okBatches
    $shortCircuitedBatches = @($validBatches | Where-Object { -not [string]::IsNullOrWhiteSpace($_.short_circuit_reason) }).Count
    $totalPlanned = [int64]0
    $totalExecuted = [int64]0
    $totalNotExecuted = [int64]0
    $totalDispatches = [int64]0
    $totalBatchInTok = [int64]0
    $totalBatchUncachedIn = [int64]0
    $hasAnyBatchUncached = $false
    foreach ($b in $validBatches) {
        $totalPlanned += $b.planned
        $totalExecuted += $b.executed
        $totalNotExecuted += $b.not_executed
        $totalDispatches += $b.dispatch_count
        $totalBatchInTok += $b.total_in_tok
        if ($null -ne $b.total_uncached_in_tok) {
            $hasAnyBatchUncached = $true
            $totalBatchUncachedIn += [int64]$b.total_uncached_in_tok
        }
    }
    $batchSuccessRate = if ($totalBatches -gt 0) { [Math]::Round(($okBatches * 100.0) / $totalBatches, 1) } else { 0.0 }

    $recentBatches = @($validBatches |
        Sort-Object -Property @{ Expression = { $_.started_at }; Descending = $true }, @{ Expression = { $_.run_stamp }; Descending = $true }, @{ Expression = { $_.batch_id }; Descending = $true } |
        Select-Object -First 10 |
        ForEach-Object {
            [pscustomobject]@{
                batch_id              = $_.batch_id
                started_at            = $_.started_at
                mode                  = $_.mode
                tag                   = $_.tag
                session_mode          = $_.session_mode
                ok                    = $_.ok
                gateway_lifecycle     = $_.gateway_lifecycle
                short_circuit_reason  = $_.short_circuit_reason
                planned               = $_.planned
                executed              = $_.executed
                dispatch_count        = $_.dispatch_count
                success               = $_.success
                fail                  = $_.fail
                paused                = $_.paused
                skipped               = $_.skipped
                not_executed          = $_.not_executed
                total_dur_s           = $_.total_dur_s
                total_in_tok          = $_.total_in_tok
                total_uncached_in_tok = $_.total_uncached_in_tok
                total_out_tok         = $_.total_out_tok
            }
        })

    $topFailReasons = @($ledgerData.fail_reasons |
        Select-Object -First 10 |
        ForEach-Object {
            [pscustomobject]@{
                fail_reason = (ConvertTo-DailyDesensitizedText -Text ([string]$_.fail_reason))
                count       = [int]$_.count
            }
        })

    $overall = $ledgerData.overall
    return [pscustomobject]@{
        schema_version = 1
        since          = $windowSince
        days           = $windowDays
        brain          = $Brain
        reference_date = $refDate.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        batches        = [pscustomobject]@{
            total_batches            = $totalBatches
            ok_batches               = $okBatches
            failed_batches           = $failedBatches
            short_circuited_batches  = $shortCircuitedBatches
            total_planned_items      = $totalPlanned
            total_executed_items     = $totalExecuted
            total_not_executed_items = $totalNotExecuted
            total_dispatch_count     = $totalDispatches
            total_in_tok             = $totalBatchInTok
            total_uncached_in_tok    = if ($hasAnyBatchUncached) { $totalBatchUncachedIn } else { $null }
            batch_success_rate_pct   = $batchSuccessRate
            malformed_batch_files    = @($malformedFiles | Sort-Object | ForEach-Object { ConvertTo-DailyDesensitizedText -Text $_ })
            recent_batches           = $recentBatches
        }
        attempts       = [pscustomobject]@{
            runs                         = $overall.runs
            success                      = $overall.success
            fail                         = $overall.fail
            paused                       = $overall.paused
            timeout                      = $overall.timeout
            preflight_fail               = $overall.preflight_fail
            policy_refusal               = $overall.policy_refusal
            runtime_failure              = $overall.runtime_failure
            unknown_interrupted          = $overall.unknown_interrupted
            success_rate_pct             = $overall.success_rate_pct
            operational_success_rate_pct = $overall.operational_success_rate_pct
            total_in_tok                 = $overall.total_in_tok
            total_out_tok                = $overall.total_out_tok
            total_cache_read             = $overall.total_cache_read
            total_uncached_in_tok        = $overall.total_uncached_in_tok
            avg_in_tok                   = $overall.avg_in_tok
            avg_uncached_in_tok          = $overall.avg_uncached_in_tok
            avg_cache_hit_pct            = $overall.avg_cache_hit_pct
            daily_trend                  = @($ledgerData.period_breakdown)
            macro_breakdown              = @($ledgerData.macro_breakdown)
            stage_breakdown              = @($ledgerData.stage_breakdown)
            top_fail_reasons             = $topFailReasons
        }
    }
}

function Format-DailyDashboardMarkdown {
    param([Parameter(Mandatory)][object]$Dashboard)

    $b = $Dashboard.batches
    $a = $Dashboard.attempts
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('# 日常只读健康与额度仪表盘')
    $lines.Add('')
    $lines.Add("- 统计窗口：``since=$($Dashboard.since)`` · ``days=$($Dashboard.days)`` · ``brain=$($Dashboard.brain)`` · ``reference_date=$($Dashboard.reference_date)``")
    $lines.Add('')
    $lines.Add('## 批次健康（batches）')
    $lines.Add('')
    $lines.Add("- 批次汇总：总计 **$($b.total_batches)**（成功 **$($b.ok_batches)** · 失败 **$($b.failed_batches)** · 短路 **$($b.short_circuited_batches)** · 成功率 **$($b.batch_success_rate_pct)%**）")
    $lines.Add("- 编排条目：planned **$($b.total_planned_items)** · executed **$($b.total_executed_items)** · not_executed **$($b.total_not_executed_items)**")
    if ($b.malformed_batch_files.Count -gt 0) {
        $badList = ($b.malformed_batch_files | ForEach-Object { "``$(Format-DailyMarkdownCell $_)``" }) -join ', '
        $lines.Add("- 损坏或版本不兼容的批次 JSON（$($b.malformed_batch_files.Count)）：$badList")
    }
    if ($b.recent_batches.Count -gt 0) {
        $lines.Add('')
        $lines.Add('| batch_id | mode | session_mode | ok | planned | executed | dispatches | lifecycle | short_circuit | in_tok | uncached_in |')
        $lines.Add('|---|---|---|---|---|---|---|---|---|---|---|')
        foreach ($rb in $b.recent_batches) {
            $okStr = if ($rb.ok) { 'true' } else { 'false' }
            $uncachedCell = if ($null -ne $rb.total_uncached_in_tok) { [string]$rb.total_uncached_in_tok } else { '-' }
            $lines.Add("| ``$(Format-DailyMarkdownCell $rb.batch_id)`` | ``$(Format-DailyMarkdownCell $rb.mode)`` | ``$(Format-DailyMarkdownCell $rb.session_mode)`` | $okStr | $($rb.planned) | $($rb.executed) | $($rb.dispatch_count) | ``$(Format-DailyMarkdownCell $rb.gateway_lifecycle)`` | $(Format-DailyMarkdownCell $rb.short_circuit_reason) | $($rb.total_in_tok) | $uncachedCell |")
        }
    }
    else {
        $lines.Add('- 近期批次：暂无符合窗口的 schema_version=1 批次 JSON。')
    }

    $lines.Add('')
    $lines.Add('## 派单尝试与额度（attempts）')
    $lines.Add('')
    $avgInStr = if ($null -ne $a.avg_in_tok) { [string]$a.avg_in_tok } else { '-' }
    $avgUncachedStr = if ($null -ne $a.avg_uncached_in_tok) { [string]$a.avg_uncached_in_tok } else { '-' }
    $cacheStr = if ($null -ne $a.avg_cache_hit_pct) { "$($a.avg_cache_hit_pct)%" } else { '-' }
    $lines.Add("- 尝试汇总：runs **$($a.runs)**（success **$($a.success)** · fail **$($a.fail)** · paused **$($a.paused)** · timeout **$($a.timeout)** · preflight_fail **$($a.preflight_fail)** · 总成功率 **$($a.success_rate_pct)%** · 排除策略拒绝运行成功率 **$($a.operational_success_rate_pct)%**）")
    $lines.Add("- 失败分层：``policy_refusal=$($a.policy_refusal)`` · ``runtime_failure=$($a.runtime_failure)`` · ``unknown_interrupted=$($a.unknown_interrupted)``")
    $lines.Add("- Token 额度：``total_in=$($a.total_in_tok)`` · ``total_uncached_in=$($a.total_uncached_in_tok)`` · ``total_out=$($a.total_out_tok)`` · ``avg_in=$avgInStr`` · ``avg_uncached_in=$avgUncachedStr`` · ``avg_cache_hit=$cacheStr``")

    if ($a.daily_trend.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### 每日趋势')
        $lines.Add('')
        $lines.Add('| date | runs | success | fail | paused | timeout | success_rate_pct | total_in_tok | total_out_tok |')
        $lines.Add('|---|---|---|---|---|---|---|---|---|')
        foreach ($d in $a.daily_trend) {
            $lines.Add("| $($d.category) | $($d.runs) | $($d.success) | $($d.fail) | $($d.paused) | $($d.timeout) | $($d.success_rate_pct) | $($d.total_in_tok) | $($d.total_out_tok) |")
        }
    }

    if ($a.macro_breakdown.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### 宏细分')
        $lines.Add('')
        $lines.Add('| category | runs | success | fail | paused | success_rate_pct | avg_in_tok | avg_cache_hit_pct |')
        $lines.Add('|---|---|---|---|---|---|---|---|')
        foreach ($m in $a.macro_breakdown) {
            $mAvgIn = if ($null -ne $m.avg_in_tok) { [string]$m.avg_in_tok } else { '-' }
            $mCache = if ($null -ne $m.avg_cache_hit_pct) { [string]$m.avg_cache_hit_pct } else { '-' }
            $lines.Add("| $($m.category) | $($m.runs) | $($m.success) | $($m.fail) | $($m.paused) | $($m.success_rate_pct) | $mAvgIn | $mCache |")
        }
    }

    if ($a.stage_breakdown.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### 阶段细分')
        $lines.Add('')
        $lines.Add('| stage | runs | success | fail | paused | success_rate_pct | avg_in_tok |')
        $lines.Add('|---|---|---|---|---|---|---|')
        foreach ($s in $a.stage_breakdown) {
            $sAvgIn = if ($null -ne $s.avg_in_tok) { [string]$s.avg_in_tok } else { '-' }
            $lines.Add("| $($s.category) | $($s.runs) | $($s.success) | $($s.fail) | $($s.paused) | $($s.success_rate_pct) | $sAvgIn |")
        }
    }

    if ($a.top_fail_reasons.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Top 失败原因')
        $lines.Add('')
        $lines.Add('| fail_reason | count |')
        $lines.Add('|---|---|')
        foreach ($fr in $a.top_fail_reasons) {
            $lines.Add("| $(Format-DailyMarkdownCell $fr.fail_reason) | $($fr.count) |")
        }
    }

    return ($lines -join "`n")
}

if ($_cliIsDirect) {
    if ($_cliBoundDays -and -not [string]::IsNullOrWhiteSpace($_cliSince)) {
        throw '不能同时指定 -Days 与 -Since，请二选一。'
    }

    $callParams = @{
        Since         = $_cliSince
        Brain         = $_cliBrain
        LedgerPath    = $_cliLedgerPath
        TracesDir     = $_cliTracesDir
        ReferenceDate = $_cliReferenceDate
    }
    if ($_cliBoundDays -or [string]::IsNullOrWhiteSpace($_cliSince)) {
        $callParams['Days'] = $_cliDays
    }

    $dashboard = Get-DailyDashboardData @callParams
    $outputText = if ($_cliJson) {
        $dashboard | ConvertTo-Json -Depth 8
    }
    else {
        Format-DailyDashboardMarkdown -Dashboard $dashboard
    }

    if (-not [string]::IsNullOrWhiteSpace($_cliOutputPath)) {
        $outDir = Split-Path -Parent $_cliOutputPath
        if (-not [string]::IsNullOrWhiteSpace($outDir)) {
            New-Item -ItemType Directory -Force -Path $outDir | Out-Null
        }
        [IO.File]::WriteAllText($_cliOutputPath, $outputText + "`n", [Text.UTF8Encoding]::new($false))
    }

    Write-Output $outputText
}
