#Requires -Version 7.5
<#
只读聚合 docs/runs/ledger.csv，按任务类别输出成功率、耗时与 token 统计基线。
用法：
  scripts/report-ledger.ps1
  scripts/report-ledger.ps1 -Since 2026-11-18
  scripts/report-ledger.ps1 -Brain all -Json
  scripts/report-ledger.ps1 -ByMacro
  scripts/report-ledger.ps1 -ByStage
  scripts/report-ledger.ps1 -RecentDays 14 -ByStage
  scripts/report-ledger.ps1 -ByPeriod daily
  scripts/report-ledger.ps1 -ByPeriod weekly -Since 2026-11-24
#>
[CmdletBinding()]
param(
    [string]$LedgerPath = '',
    [string]$Since = '',
    [ValidateRange(0, 3650)][int]$RecentDays = 0,
    [string]$Brain = 'codex',
    [switch]$ByMacro,
    [switch]$ByStage,
    [ValidateSet('', 'daily', 'weekly')][string]$ByPeriod = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

function Get-LedgerTaskCategory {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Slug)

    $s = $Slug.ToLowerInvariant()
    switch -Regex ($s) {
        '^skill-macro|^macro-|^m3-' { return 'macro' }
        'xhs' { return 'xhs' }
        'taobao|jd-' { return 'taobao_jd' }
        'bluetooth' { return 'bluetooth' }
        'wechat' { return 'wechat' }
        '^p0-' { return 'p0' }
        'bili' { return 'bili' }
        '^stage6' { return 'stage6' }
        default { return 'other' }
    }
}

function Get-LedgerMacroSubcategory {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Slug)

    $s = $Slug.ToLowerInvariant()
    switch -Regex ($s) {
        'xhs' { return 'macro:xhs' }
        'taobao' { return 'macro:taobao' }
        'wechat' { return 'macro:wechat' }
        'jd' { return 'macro:jd' }
        'bili' { return 'macro:bili' }
        'settings|calculator|clock|calendar|filemanager|notes|gallery|weather|recorder|browser|music|notif' { return 'macro:system' }
        'douyin|zhihu|weibo' { return 'macro:social' }
        'daily-batch' { return 'macro:batch' }
        default { return 'macro:other' }
    }
}

function Get-LedgerFailureBucket {
    param(
        [AllowNull()][AllowEmptyString()][string]$Result = '',
        [AllowNull()][AllowEmptyString()][string]$FailReason = '',
        [AllowNull()][AllowEmptyString()][string]$Slug = '',
        [AllowNull()][AllowEmptyString()][string]$Note = ''
    )

    $res = if ($null -eq $Result) { '' } else { $Result.Trim().ToLowerInvariant() }
    if ($res -in @('success', 'pass', 'paused')) {
        return ''
    }

    $reason = if ($null -eq $FailReason) { '' } else { $FailReason.Trim().ToLowerInvariant() }
    $s = if ($null -eq $Slug) { '' } else { $Slug.Trim() }
    $n = if ($null -eq $Note) { '' } else { $Note.Trim() }

    if ($reason -in @('safety-denied', 'confirm-timeout', 'stale-context')) {
        return 'policy_refusal'
    }
    if ($reason -ceq 'perm-missing' -and (
        $s -match '(?i)(?:^|[-_])(neg|unauth|revoked|deny|stage6b3a)(?:[-_]|$)' -or
        $n -match '(?i)\bneg\b|expected-refusal'
    )) {
        return 'policy_refusal'
    }
    if ($res -ceq 'timeout' -or
        $reason -in @('dispatch-timeout', 'in-flight-tool-interrupted', 'mcp-transport-failure') -or
        $n -match '(?i)in-flight-tool-interrupted|mcp-transport-failure') {
        return 'unknown_interrupted'
    }
    return 'runtime_failure'
}

function Get-LedgerStageTag {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Slug)

    $s = $Slug.ToLowerInvariant()
    if ($s -match '^(stage\d+(?:[a-z]\d*)*)(?:[-_]|$)') {
        return $Matches[1]
    }
    return ''
}

function Get-LedgerPeriodKey {
    param(
        [AllowNull()][AllowEmptyString()][string]$RawTime,
        [Parameter(Mandatory)][ValidateSet('daily', 'weekly')][string]$Period
    )

    if ([string]::IsNullOrWhiteSpace($RawTime)) { return 'unknown' }
    $dt = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse(
            $RawTime.Trim(),
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AllowWhiteSpaces,
            [ref]$dt)) {
        return 'unknown'
    }
    if ($Period -ceq 'daily') {
        return $dt.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    }
    $isoYear = [Globalization.ISOWeek]::GetYear($dt.DateTime)
    $isoWeek = [Globalization.ISOWeek]::GetWeekOfYear($dt.DateTime)
    return ("{0:D4}-W{1:D2}" -f $isoYear, $isoWeek)
}

function Try-ParseLedgerNumber {
    param([AllowNull()][AllowEmptyString()][string]$Raw)

    if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
    $val = 0.0
    if ([double]::TryParse($Raw.Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$val)) {
        return $val
    }
    return $null
}

function Get-LedgerMedian {
    param([double[]]$Values)

    if ($null -eq $Values -or $Values.Count -eq 0) { return $null }
    $sorted = @($Values | Sort-Object)
    $mid = [int][Math]::Floor($sorted.Count / 2)
    if (($sorted.Count % 2) -eq 1) {
        return [Math]::Round($sorted[$mid], 2)
    }
    return [Math]::Round((($sorted[$mid - 1] + $sorted[$mid]) / 2.0), 2)
}

function Get-LedgerGroupStats {
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowEmptyCollection()][object[]]$Rows
    )

    $list = @($Rows)
    $total = $list.Count
    $success = @($list | Where-Object { $_.result -ceq 'success' -or $_.result -ceq 'pass' }).Count
    $fail = @($list | Where-Object { $_.result -ceq 'fail' }).Count
    $paused = @($list | Where-Object { $_.result -ceq 'paused' }).Count
    $timeout = @($list | Where-Object { $_.result -ceq 'timeout' }).Count
    $preflight = @($list | Where-Object { $_.result -ceq 'preflight-fail' }).Count
    $other = $total - $success - $fail - $paused - $timeout - $preflight

    $durs = [Collections.Generic.List[double]]::new()
    $inToks = [Collections.Generic.List[double]]::new()
    $outToks = [Collections.Generic.List[double]]::new()
    $uncachedInToks = [Collections.Generic.List[double]]::new()
    $cacheRatios = [Collections.Generic.List[double]]::new()
    [double]$inSum = 0.0
    [double]$outSum = 0.0
    [double]$cacheReadSum = 0.0
    [double]$uncachedInSum = 0.0
    $policyRefusal = 0
    $runtimeFailure = 0
    $unknownInterrupted = 0

    foreach ($row in $list) {
        $resStr = if ($null -ne $row.PSObject.Properties['result'] -and $null -ne $row.result) { [string]$row.result } else { '' }
        $frStr = if ($null -ne $row.PSObject.Properties['fail_reason'] -and $null -ne $row.fail_reason) { [string]$row.fail_reason } else { '' }
        $slugStr = if ($null -ne $row.PSObject.Properties['slug'] -and $null -ne $row.slug) { [string]$row.slug } else { '' }
        $noteStr = if ($null -ne $row.PSObject.Properties['note'] -and $null -ne $row.note) { [string]$row.note } else { '' }
        $bucket = Get-LedgerFailureBucket -Result $resStr -FailReason $frStr -Slug $slugStr -Note $noteStr
        switch ($bucket) {
            'policy_refusal' { $policyRefusal++ }
            'runtime_failure' { $runtimeFailure++ }
            'unknown_interrupted' { $unknownInterrupted++ }
        }

        $d = Try-ParseLedgerNumber $row.dur_s
        if ($null -ne $d) { $durs.Add($d) }
        $inV = Try-ParseLedgerNumber $row.in_tok
        if ($null -ne $inV) {
            $inToks.Add($inV)
            $inSum += $inV
            $cr = Try-ParseLedgerNumber $row.cache_read
            $crVal = if ($null -ne $cr -and $cr -ge 0) { $cr } else { 0.0 }
            $cacheReadSum += $crVal
            $uncachedVal = [Math]::Max(0.0, $inV - $crVal)
            $uncachedInToks.Add($uncachedVal)
            $uncachedInSum += $uncachedVal
            if ($null -ne $cr -and $inV -gt 0) {
                $cacheRatios.Add($cr / $inV)
            }
        }
        $outV = Try-ParseLedgerNumber $row.out_tok
        if ($null -ne $outV) {
            $outToks.Add($outV)
            $outSum += $outV
        }
    }

    $successRate = if ($total -gt 0) { [Math]::Round(($success * 100.0) / $total, 1) } else { 0.0 }
    $opDenom = $total - $policyRefusal
    $opSuccessRate = if ($opDenom -gt 0) { [Math]::Round(($success * 100.0) / $opDenom, 1) } else { 0.0 }
    $avgDur = if ($durs.Count -gt 0) { [Math]::Round((($durs | Measure-Object -Average).Average), 1) } else { $null }
    $medDur = Get-LedgerMedian $durs.ToArray()
    $totalIn = if ($inToks.Count -gt 0) { [int64][Math]::Round($inSum, 0) } else { [int64]0 }
    $totalOut = if ($outToks.Count -gt 0) { [int64][Math]::Round($outSum, 0) } else { [int64]0 }
    $totalCacheRead = if ($inToks.Count -gt 0) { [int64][Math]::Round($cacheReadSum, 0) } else { [int64]0 }
    $totalUncachedIn = if ($uncachedInToks.Count -gt 0) { [int64][Math]::Round($uncachedInSum, 0) } else { [int64]0 }
    $avgIn = if ($inToks.Count -gt 0) { [int64][Math]::Round((($inToks | Measure-Object -Average).Average), 0) } else { $null }
    $avgUncachedIn = if ($uncachedInToks.Count -gt 0) { [int64][Math]::Round((($uncachedInToks | Measure-Object -Average).Average), 0) } else { $null }
    $avgOut = if ($outToks.Count -gt 0) { [int64][Math]::Round((($outToks | Measure-Object -Average).Average), 0) } else { $null }
    $avgCacheRate = if ($cacheRatios.Count -gt 0) { [Math]::Round((($cacheRatios | Measure-Object -Average).Average) * 100.0, 1) } else { $null }

    return [pscustomobject]@{
        category = $Name
        runs = $total
        success = $success
        fail = $fail
        paused = $paused
        timeout = $timeout
        preflight_fail = $preflight
        other = $other
        policy_refusal = $policyRefusal
        runtime_failure = $runtimeFailure
        unknown_interrupted = $unknownInterrupted
        success_rate_pct = $successRate
        operational_success_rate_pct = $opSuccessRate
        avg_dur_s = $avgDur
        median_dur_s = $medDur
        total_in_tok = $totalIn
        total_out_tok = $totalOut
        total_cache_read = $totalCacheRead
        total_uncached_in_tok = $totalUncachedIn
        avg_in_tok = $avgIn
        avg_uncached_in_tok = $avgUncachedIn
        avg_out_tok = $avgOut
        avg_cache_hit_pct = $avgCacheRate
    }
}

function Get-LedgerReportData {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$SinceDate = '',
        [ValidateRange(0, 3650)][int]$RecentDays = 0,
        [string]$BrainFilter = 'codex',
        [ValidateSet('', 'daily', 'weekly')][string]$Period = '',
        [Nullable[DateTime]]$ReferenceDate = $null
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "找不到台账文件：$Path"
    }
    if ($RecentDays -gt 0 -and -not [string]::IsNullOrWhiteSpace($SinceDate)) {
        throw '不能同时指定 -Since 与 -RecentDays，请二选一。'
    }
    if (-not [string]::IsNullOrWhiteSpace($SinceDate) -and $SinceDate -notmatch '^\d{4}-\d{2}-\d{2}$') {
        throw "Since 日期格式须为 YYYY-MM-DD：$SinceDate"
    }

    $refDate = if ($null -ne $ReferenceDate) { [DateTime]$ReferenceDate } else { [DateTime]::Now }
    $effectiveSince = $SinceDate
    if ($RecentDays -gt 0) {
        $effectiveSince = $refDate.Date.AddDays(-($RecentDays - 1)).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    }

    $rawRows = @(Import-Csv -LiteralPath $Path -Encoding utf8)
    $filtered = [Collections.Generic.List[object]]::new()
    foreach ($row in $rawRows) {
        if ($BrainFilter -cne 'all' -and ([string]$row.brain) -cne $BrainFilter) { continue }
        $t = [string]$row.time
        if (-not [string]::IsNullOrWhiteSpace($effectiveSince)) {
            if ($t -notmatch '^\d{4}-\d{2}-\d{2}') { continue }
            if ($t.Substring(0, 10) -lt $effectiveSince) { continue }
        }
        $filtered.Add($row)
    }

    $order = @('xhs', 'taobao_jd', 'bluetooth', 'wechat', 'p0', 'bili', 'macro', 'stage6', 'other')
    $grouped = @{}
    foreach ($cat in $order) { $grouped[$cat] = [Collections.Generic.List[object]]::new() }

    $macroOrder = @('macro:xhs', 'macro:taobao', 'macro:wechat', 'macro:jd', 'macro:bili', 'macro:system', 'macro:social', 'macro:batch', 'macro:other')
    $macroGrouped = @{}
    foreach ($sub in $macroOrder) { $macroGrouped[$sub] = [Collections.Generic.List[object]]::new() }

    $stageGrouped = @{}

    foreach ($row in $filtered) {
        $slug = [string]$row.slug
        $cat = Get-LedgerTaskCategory $slug
        $grouped[$cat].Add($row)
        if ($cat -ceq 'macro') {
            $sub = Get-LedgerMacroSubcategory $slug
            $macroGrouped[$sub].Add($row)
        }
        $stageTag = Get-LedgerStageTag $slug
        if (-not [string]::IsNullOrWhiteSpace($stageTag)) {
            if (-not $stageGrouped.ContainsKey($stageTag)) {
                $stageGrouped[$stageTag] = [Collections.Generic.List[object]]::new()
            }
            $stageGrouped[$stageTag].Add($row)
        }
    }

    $categories = [Collections.Generic.List[object]]::new()
    foreach ($cat in $order) {
        if ($grouped[$cat].Count -gt 0) {
            $categories.Add((Get-LedgerGroupStats -Name $cat -Rows $grouped[$cat].ToArray()))
        }
    }

    $macroBreakdown = [Collections.Generic.List[object]]::new()
    foreach ($sub in $macroOrder) {
        if ($macroGrouped[$sub].Count -gt 0) {
            $macroBreakdown.Add((Get-LedgerGroupStats -Name $sub -Rows $macroGrouped[$sub].ToArray()))
        }
    }

    $stageBreakdown = [Collections.Generic.List[object]]::new()
    foreach ($stageName in @($stageGrouped.Keys | Sort-Object)) {
        $stageBreakdown.Add((Get-LedgerGroupStats -Name $stageName -Rows $stageGrouped[$stageName].ToArray()))
    }

    $periodBreakdown = [Collections.Generic.List[object]]::new()
    if (-not [string]::IsNullOrWhiteSpace($Period)) {
        $periodGrouped = @{}
        foreach ($row in $filtered) {
            $key = Get-LedgerPeriodKey -RawTime ([string]$row.time) -Period $Period
            if (-not $periodGrouped.ContainsKey($key)) {
                $periodGrouped[$key] = [Collections.Generic.List[object]]::new()
            }
            $periodGrouped[$key].Add($row)
        }
        $sortedKeys = @($periodGrouped.Keys | Sort-Object -Property @{
            Expression = { if ($_ -ceq 'unknown') { 1 } else { 0 } }
            Ascending = $true
        }, @{
            Expression = { $_ }
            Ascending = $true
        })
        foreach ($k in $sortedKeys) {
            $periodBreakdown.Add((Get-LedgerGroupStats -Name $k -Rows $periodGrouped[$k].ToArray()))
        }
    }

    $failReasons = @($filtered |
        Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.fail_reason) } |
        Group-Object fail_reason |
        Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Name'; Ascending = $true } |
        ForEach-Object { [pscustomobject]@{ fail_reason = $_.Name; count = $_.Count } })

    return [pscustomobject]@{
        since = $effectiveSince
        recent_days = $RecentDays
        brain = $BrainFilter
        total_rows = $rawRows.Count
        matched_rows = $filtered.Count
        overall = Get-LedgerGroupStats -Name 'overall' -Rows $filtered.ToArray()
        categories = $categories.ToArray()
        macro_breakdown = $macroBreakdown.ToArray()
        stage_breakdown = $stageBreakdown.ToArray()
        period_breakdown = $periodBreakdown.ToArray()
        fail_reasons = $failReasons
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $targetPath = if ([string]::IsNullOrWhiteSpace($LedgerPath)) {
        Join-Path $repoRoot 'docs\runs\ledger.csv'
    } else {
        $LedgerPath
    }
    $report = Get-LedgerReportData -Path $targetPath -SinceDate $Since -RecentDays $RecentDays -BrainFilter $Brain -Period $ByPeriod
    if ($Json) {
        $report | ConvertTo-Json -Depth 6
        exit 0
    }
    Write-Host ("Ledger 统计（brain={0}, since={1}, matched={2}/{3}）" -f $report.brain, $(if ($report.since) { $report.since } else { 'all' }), $report.matched_rows, $report.total_rows) -ForegroundColor Cyan
    $rowsToPrint = @($report.categories) + @($report.overall)
    $rowsToPrint | Format-Table category, runs, success, fail, paused, timeout, preflight_fail, success_rate_pct, operational_success_rate_pct, avg_dur_s, median_dur_s, avg_in_tok, avg_uncached_in_tok, avg_cache_hit_pct, avg_out_tok -AutoSize
    if ($ByMacro -and $report.macro_breakdown.Count -gt 0) {
        Write-Host '宏细分统计：' -ForegroundColor Cyan
        $report.macro_breakdown | Format-Table category, runs, success, fail, paused, timeout, preflight_fail, success_rate_pct, operational_success_rate_pct, avg_dur_s, median_dur_s, avg_in_tok, avg_uncached_in_tok, avg_cache_hit_pct, avg_out_tok -AutoSize
    }
    if ($ByStage -and $report.stage_breakdown.Count -gt 0) {
        Write-Host '阶段细分统计：' -ForegroundColor Cyan
        $report.stage_breakdown | Format-Table category, runs, success, fail, paused, timeout, preflight_fail, success_rate_pct, operational_success_rate_pct, avg_dur_s, median_dur_s, avg_in_tok, avg_uncached_in_tok, avg_cache_hit_pct, avg_out_tok -AutoSize
    }
    if (-not [string]::IsNullOrWhiteSpace($ByPeriod) -and $report.period_breakdown.Count -gt 0) {
        Write-Host ("周期趋势统计（{0}）：" -f $ByPeriod) -ForegroundColor Cyan
        $report.period_breakdown | Select-Object category, runs, success, fail, paused, timeout, preflight_fail, success_rate_pct, total_in_tok, avg_in_tok, avg_cache_hit_pct, avg_dur_s, median_dur_s | Format-Table -AutoSize
    }
    if ($report.fail_reasons.Count -gt 0) {
        Write-Host '失败原因分布：' -ForegroundColor DarkGray
        $report.fail_reasons | Format-Table fail_reason, count -AutoSize
    }
}
