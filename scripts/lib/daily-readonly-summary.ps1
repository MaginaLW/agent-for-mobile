#Requires -Version 7.5
<#
日常只读编排简报脱敏、汇总计数、Markdown 与 JSON 摘要构建函数库。
#>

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
    $clean = [regex]::Replace($clean, '(?i)(?<![A-Za-z0-9_])[A-Z]:[\\/][^\s"''<>|)\]]+', '<local-path>')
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

function Format-DailyMarkdownCell {
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return '-' }
    $clean = ConvertTo-DailyDesensitizedText -Text $Value
    $clean = ($clean -replace "[\r\n]+", ' ').Replace('|', '\|')
    return $clean
}

function Get-DailySummaryTotals {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results)

    $planned = $Results.Count
    $cntSuccess = @($Results | Where-Object { $_.Result -ceq 'success' }).Count
    $cntPaused = @($Results | Where-Object { $_.Result -ceq 'paused' }).Count
    $cntSkipped = @($Results | Where-Object { $_.Result -ceq 'skipped' }).Count
    $cntNotExecuted = @($Results | Where-Object { $_.Result -ceq 'not_executed' }).Count
    $cntFail = $planned - $cntSuccess - $cntPaused - $cntSkipped - $cntNotExecuted
    $executed = $planned - $cntSkipped - $cntNotExecuted
    $totalDur = [int64]0
    $totalInTok = [int64]0
    $totalOutTok = [int64]0
    foreach ($r in $Results) {
        if ($null -ne $r.DurS) { $totalDur += [int64]$r.DurS }
        if ($null -ne $r.InTok) { $totalInTok += [int64]$r.InTok }
        if ($null -ne $r.OutTok) { $totalOutTok += [int64]$r.OutTok }
    }

    return [pscustomobject]@{
        planned       = $planned
        executed      = $executed
        success       = $cntSuccess
        fail          = $cntFail
        paused        = $cntPaused
        skipped       = $cntSkipped
        not_executed  = $cntNotExecuted
        total_dur_s   = $totalDur
        total_in_tok  = $totalInTok
        total_out_tok = $totalOutTok
    }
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
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [string]$BatchId = '',
        [string]$GatewayLifecycle = ''
    )

    $resolvedBatchId = if ([string]::IsNullOrWhiteSpace($BatchId)) { "daily-$RunStamp-$Tag" } else { $BatchId }
    $resolvedLifecycle = if ([string]::IsNullOrWhiteSpace($GatewayLifecycle)) { 'unknown' } else { $GatewayLifecycle }
    $totals = Get-DailySummaryTotals -Results $Results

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
    $lines.Add("- 执行汇总：总计 **$($totals.planned)**（成功 **$($totals.success)** · 暂停 **$($totals.paused)** · 失败 **$($totals.fail)** · 跳过 **$($totals.skipped)** · 未执行 **$($totals.not_executed)**），累计耗时 **$($totals.total_dur_s)s**，Token ``in=$($totals.total_in_tok) / out=$($totals.total_out_tok)``")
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

function Build-DailyJsonSummaryObject {
    param(
        [Parameter(Mandatory)][string]$RunStamp,
        [Parameter(Mandatory)][string]$StartedAtIso,
        [Parameter(Mandatory)][string]$Mode,
        [Parameter(Mandatory)][string]$Tag,
        [Parameter(Mandatory)][bool]$Ok,
        [AllowEmptyString()][string]$GatewayLifecycle = '',
        [AllowEmptyString()][string]$ShortCircuitReason = '',
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [string]$BatchId = ''
    )

    $resolvedBatchId = if ([string]::IsNullOrWhiteSpace($BatchId)) { "daily-$RunStamp-$Tag" } else { $BatchId }
    $resolvedLifecycle = if ([string]::IsNullOrWhiteSpace($GatewayLifecycle)) { 'unknown' } else { $GatewayLifecycle }
    $totals = Get-DailySummaryTotals -Results $Results
    $safeShortCircuit = ConvertTo-DailyDesensitizedText -Text $ShortCircuitReason

    $items = [Collections.Generic.List[object]]::new()
    foreach ($r in $Results) {
        $items.Add([pscustomobject]@{
            index         = [int]$r.Index
            key           = [string]$r.Key
            name          = (ConvertTo-DailyDesensitizedText -Text ([string]$r.Name))
            slug          = (ConvertTo-DailyDesensitizedText -Text ([string]$r.Slug))
            result        = [string]$r.Result
            fail_reason   = (ConvertTo-DailyDesensitizedText -Text ([string]$r.FailReason))
            dur_s         = $r.DurS
            turns         = $r.Turns
            in_tok        = $r.InTok
            out_tok       = $r.OutTok
            cache_read    = $r.CacheRead
            returned_home = [bool]$r.ReturnedHome
            exit_code     = $r.ExitCode
            note          = (ConvertTo-DailyDesensitizedText -Text ([string]$r.Note) -MaxLength 240)
        })
    }

    return [pscustomobject]@{
        schema_version       = 1
        batch_id             = (ConvertTo-DailyDesensitizedText -Text $resolvedBatchId)
        run_stamp            = $RunStamp
        started_at           = $StartedAtIso
        mode                 = (ConvertTo-DailyDesensitizedText -Text $Mode)
        tag                  = (ConvertTo-DailyDesensitizedText -Text $Tag)
        ok                   = [bool]$Ok
        gateway_lifecycle    = (ConvertTo-DailyDesensitizedText -Text $resolvedLifecycle)
        short_circuit_reason = $safeShortCircuit
        totals               = $totals
        items                = @($items.ToArray())
    }
}
