#Requires -Version 7.5
<#
日常只读编排简报脱敏、汇总计数、单会话任务卡组装/解析、Markdown 与 JSON 摘要构建函数库。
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

function Get-DailyObjectPropValue {
    param(
        [AllowNull()][object]$Object,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Get-DailySummaryTotals {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [AllowNull()][object]$SessionTotals = $null
    )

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
    $totalCacheRead = [int64]0
    $totalUncachedIn = [int64]0
    $dispatchCount = $executed

    if ($null -ne $SessionTotals) {
        $sDur = Get-DailyObjectPropValue -Object $SessionTotals -Name 'total_dur_s'
        $sIn = Get-DailyObjectPropValue -Object $SessionTotals -Name 'total_in_tok'
        $sOut = Get-DailyObjectPropValue -Object $SessionTotals -Name 'total_out_tok'
        $sCache = Get-DailyObjectPropValue -Object $SessionTotals -Name 'total_cache_read'
        $sUncached = Get-DailyObjectPropValue -Object $SessionTotals -Name 'total_uncached_in_tok'
        $sDispatches = Get-DailyObjectPropValue -Object $SessionTotals -Name 'dispatch_count'

        if ($null -ne $sDur) { $totalDur = [int64]$sDur }
        if ($null -ne $sIn) { $totalInTok = [int64]$sIn }
        if ($null -ne $sOut) { $totalOutTok = [int64]$sOut }
        if ($null -ne $sCache) { $totalCacheRead = [int64]$sCache }
        if ($null -ne $sUncached) {
            $totalUncachedIn = [int64]$sUncached
        }
        else {
            $totalUncachedIn = [Math]::Max([int64]0, $totalInTok - $totalCacheRead)
        }
        if ($null -ne $sDispatches) { $dispatchCount = [int]$sDispatches }
    }
    else {
        foreach ($r in $Results) {
            if ($null -ne $r.DurS) { $totalDur += [int64]$r.DurS }
            if ($null -ne $r.InTok) {
                $rowIn = [int64]$r.InTok
                $rowCache = if ($null -ne $r.CacheRead) { [int64]$r.CacheRead } else { [int64]0 }
                $totalInTok += $rowIn
                $totalCacheRead += $rowCache
                $totalUncachedIn += [Math]::Max([int64]0, $rowIn - $rowCache)
            }
            if ($null -ne $r.OutTok) { $totalOutTok += [int64]$r.OutTok }
        }
    }

    return [pscustomobject]@{
        planned               = $planned
        executed              = $executed
        success               = $cntSuccess
        fail                  = $cntFail
        paused                = $cntPaused
        skipped               = $cntSkipped
        not_executed          = $cntNotExecuted
        total_dur_s           = $totalDur
        total_in_tok          = $totalInTok
        total_out_tok         = $totalOutTok
        total_cache_read      = $totalCacheRead
        total_uncached_in_tok = $totalUncachedIn
        dispatch_count        = $dispatchCount
    }
}

function Test-DailySingleSessionPlanEligible {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items)

    if ($null -eq $Items -or $Items.Count -eq 0) {
        throw 'single-session 模式至少需要 1 项只读任务。'
    }
    if ($Items.Count -gt 6) {
        throw "single-session 模式最多支持 6 项任务（当前 $($Items.Count) 项）；大规模套件（如 builtin）请使用 -SessionMode per-task。"
    }
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $item = $Items[$i]
        if (-not [bool]$item.Readonly) {
            throw "single-session 模式仅允许纯只读任务，发现非只读项：$($item.Key)"
        }
        if ([string]$item.Key -ceq 'filemanager') {
            for ($j = $i + 1; $j -lt $Items.Count; $j++) {
                $next = $Items[$j]
                if ([bool]$next.OpensUi -and ([string]$next.AppPackage -cne [string]$item.AppPackage)) {
                    throw "single-session 模式拒绝在 filemanager 之后切换其他 UI App（$($next.Key)）：PA2553 实测 filemanager 留置前台会触发 window_id_mismatch，请使用 -SessionMode per-task。"
                }
            }
        }
    }
    return $true
}

function Build-DailySingleSessionTaskContent {
    param(
        [Parameter(Mandatory)][string]$Tag,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items,
        [Parameter(Mandatory)][bool]$ReturnHomeBetweenTasks,
        [Parameter(Mandatory)][bool]$FailFast
    )

    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("# 日常只读单会话聚合任务（$Tag）")
    $lines.Add('')
    $lines.Add('在单次会话内按以下严格顺序串行完成全部子任务，并在末尾一次性回报每项结构化观察。')
    $lines.Add('')
    $lines.Add('## 批次硬约束（必守）')
    $lines.Add('')
    $lines.Add('1. **零重试与最小调用**：严格按 1..N 顺序逐项执行；每项仅执行一次，绝不重复重试同一失败项；任务卡已指名宏名时直接调用 `skill_macro_exec`，禁止前置调用 `skill_macro_list`、`device_info`、`foreground_app` 或 `skillpack_lookup`。')
    if ($ReturnHomeBetweenTasks) {
        $lines.Add('2. **跨 UI App 切离前台**：仅在紧邻上一个开启 UI 的任务包名与当前任务包名不同时，先调用一次 `press_key(key="home")` 回到桌面，再执行当前任务；`opens_ui=false` 的 API/通知任务无需切桌面。')
    }
    else {
        $lines.Add('2. **前台切换**：当前批次允许不自动回桌面，但仍需严格核对每项 `ctx.app` 前台包名。')
    }
    $lines.Add('3. **安全终态即整批中止**：任一子项遇到 `E_BLOCKED`、`E_CONFIRM_REQUIRED`、`E_CONFIRM_TIMEOUT`、`E_STALE_REF`、`E_PERM_MISSING` 或 `E_CHANNEL_DOWN` 时，必须**立即停止**执行后续所有子项，严禁重试或输出 `[AWAIT_CONFIRM]`；整单第一行报 `结果：失败`，并把尚未执行的剩余子项在结构化行中标为 `status=skipped`。')
    if ($FailFast) {
        $lines.Add('4. **快速失败（FailFast=true）**：任一子项出现普通失败或 `paused` 时立即停止后续子项，剩余未执行项标为 `status=skipped`。')
    }
    else {
        $lines.Add('4. **非安全失败容错（FailFast=false）**：若遇非安全类失败或 `handoff_required` 需要人工前置（尚未调用任何危险工具），记录该项 `status=fail` 或 `status=paused` 后继续执行下一子项。')
    }
    $lines.Add('5. **结构化回报格式（必须严格匹配）**：在 `关键观察：` 下必须为下面列出的每一个子项输出**恰好一行**以 `[ITEM ...]` 开头的脱敏摘要（严禁摘录验证码、手机号、密码、token 或私人正文）：')
    $lines.Add('   `[ITEM <key> | status=success|fail|paused|skipped | reason=<none或短原因>] <单行脱敏摘要>`')
    $lines.Add('   当全部子项均为 `success` 或 `paused` 时第一行输出 `结果：成功`；只要任一子项为 `fail` 或触发安全中止，第一行必须输出 `结果：失败`。')
    $lines.Add('')
    $lines.Add('## 子任务清单')
    $lines.Add('')

    $prevUiPackage = ''
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $item = $Items[$i]
        $idx = $i + 1
        $needHome = (
            $ReturnHomeBetweenTasks -and
            [bool]$item.OpensUi -and
            -not [string]::IsNullOrWhiteSpace($prevUiPackage) -and
            ([string]$item.AppPackage -cne $prevUiPackage)
        )
        $homeHint = if ($needHome) { '（执行前先 `press_key(key="home")`）' } else { '' }
        $lines.Add("### $idx. [$($item.Key)] $($item.Name)$homeHint")
        $lines.Add("- 目标包名：``$($item.AppPackage)`` · ``opens_ui=$([bool]$item.OpensUi)``")
        $lines.Add('')
        $body = ([string]$item.SourceContent).Replace("`r`n", "`n").Trim()
        if (-not [string]::IsNullOrWhiteSpace($body)) {
            foreach ($bLine in ($body -split "`n")) {
                $lines.Add($bLine)
            }
        }
        $lines.Add('')
        if ([bool]$item.OpensUi) {
            $prevUiPackage = [string]$item.AppPackage
        }
    }

    return ($lines -join "`n")
}

function Parse-DailySingleSessionItemReports {
    param(
        [AllowEmptyCollection()][string[]]$DispatchLines,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items,
        [Parameter(Mandatory)][string]$DispatchResult,
        [AllowEmptyString()][string]$DispatchFailReason = '',
        [AllowEmptyString()][string]$HardStopReason = '',
        [Parameter(Mandatory)][bool]$FailFast,
        [Parameter(Mandatory)][string]$BatchSlug,
        [AllowEmptyString()][string]$TraceFile = ''
    )

    $expectedCounts = @{}
    foreach ($it in $Items) {
        $ek = ([string]$it.Key).ToLowerInvariant()
        if (-not $expectedCounts.ContainsKey($ek)) { $expectedCounts[$ek] = 0 }
        $expectedCounts[$ek]++
    }

    $parsedByKey = @{}
    $unexpectedKeys = [Collections.Generic.List[string]]::new()
    $malformedItemLines = 0
    if ($null -ne $DispatchLines) {
        $itemRegex = '^\s*(?:[-*>]\s*)?\[ITEM\s+(?<key>[A-Za-z0-9_-]+)\s*\|\s*status=(?<status>success|fail|paused|skipped)\s*\|\s*reason=(?<reason>[^\]]+)\]\s*(?<summary>.*)$'
        foreach ($line in $DispatchLines) {
            $text = [string]$line
            if ($text -match $itemRegex) {
                $k = $Matches['key'].Trim().ToLowerInvariant()
                if (-not $expectedCounts.ContainsKey($k)) {
                    $unexpectedKeys.Add($k)
                    continue
                }
                $st = $Matches['status'].Trim().ToLowerInvariant()
                $rsn = $Matches['reason'].Trim()
                if ($rsn -ceq 'none' -or $rsn -ceq '-') { $rsn = '' }
                $sum = ConvertTo-DailyDesensitizedText -Text $Matches['summary'] -MaxLength 400
                if (-not $parsedByKey.ContainsKey($k)) {
                    $parsedByKey[$k] = [Collections.Generic.Queue[object]]::new()
                }
                $parsedByKey[$k].Enqueue([pscustomobject]@{
                    Status  = $st
                    Reason  = (ConvertTo-DailyDesensitizedText -Text $rsn -MaxLength 80)
                    Summary = $sum
                })
            }
            elseif ($text -match '^\s*(?:[-*>]\s*)?\[ITEM\b' -and $text -notmatch '^\s*`?\[ITEM\s+<key>') {
                $malformedItemLines++
            }
        }
    }

    $extraDuplicateKeys = [Collections.Generic.List[string]]::new()
    foreach ($ek in $expectedCounts.Keys) {
        if ($parsedByKey.ContainsKey($ek) -and $parsedByKey[$ek].Count -gt $expectedCounts[$ek]) {
            $extraDuplicateKeys.Add($ek)
        }
    }
    $reportProtocolInvalid = ($unexpectedKeys.Count -gt 0 -or $extraDuplicateKeys.Count -gt 0 -or $malformedItemLines -gt 0)

    $results = [Collections.Generic.List[object]]::new()
    $hardStopTriggered = -not [string]::IsNullOrWhiteSpace($HardStopReason)
    $fallbackFailReason = if (-not [string]::IsNullOrWhiteSpace($DispatchFailReason)) {
        $DispatchFailReason
    }
    elseif ($hardStopTriggered) {
        $HardStopReason
    }
    else {
        'batch-dispatch-failed'
    }

    $seenFailure = $false
    $hardStopMarkedFail = $false

    for ($i = 0; $i -lt $Items.Count; $i++) {
        $item = $Items[$i]
        $idx = $i + 1
        $k = ([string]$item.Key).ToLowerInvariant()
        $entry = $null
        if ($parsedByKey.ContainsKey($k) -and $parsedByKey[$k].Count -gt 0) {
            $entry = $parsedByKey[$k].Dequeue()
        }

        $resStatus = ''
        $resReason = ''
        $resObs = ''
        $resNote = "single-session batch=$BatchSlug"

        if ($null -ne $entry) {
            $resStatus = $entry.Status
            $resReason = $entry.Reason
            $resObs = $entry.Summary
            if ($resStatus -ceq 'fail') {
                $seenFailure = $true
                if ($hardStopTriggered -and $resReason -ceq $HardStopReason) {
                    $hardStopMarkedFail = $true
                }
                if ($hardStopTriggered -and [string]::IsNullOrWhiteSpace($resReason)) {
                    $resReason = $HardStopReason
                    $hardStopMarkedFail = $true
                }
                elseif ([string]::IsNullOrWhiteSpace($resReason)) {
                    $resReason = $fallbackFailReason
                }
            }
            elseif ($resStatus -ceq 'paused') {
                $seenFailure = $true
            }
            elseif ($resStatus -ceq 'skipped' -and [string]::IsNullOrWhiteSpace($resReason)) {
                $resReason = if ($hardStopTriggered) { "short-circuited-by-$HardStopReason" } else { 'batch-skipped' }
            }
        }
        else {
            # Fail-closed 兜底：缺失报告项绝不默认标为 success
            if ($hardStopTriggered) {
                if (-not $hardStopMarkedFail) {
                    $resStatus = 'fail'
                    $resReason = $HardStopReason
                    $hardStopMarkedFail = $true
                    $seenFailure = $true
                    $resObs = "单会话在当前项附近触发安全/权限终态（$HardStopReason），后续项已终止。"
                }
                else {
                    $resStatus = 'skipped'
                    $resReason = "short-circuited-by-$HardStopReason"
                    $resObs = ''
                }
            }
            elseif ($DispatchResult -notin @('success', 'paused')) {
                if ($FailFast -and $seenFailure) {
                    $resStatus = 'skipped'
                    $resReason = 'fail-fast-skipped'
                }
                else {
                    $resStatus = 'fail'
                    $resReason = $fallbackFailReason
                    $seenFailure = $true
                }
            }
            else {
                $resStatus = 'fail'
                $resReason = 'missing-item-report'
                $seenFailure = $true
                $resObs = '单会话未返回该子项 [ITEM] 结构化摘要，按 fail-closed 记为失败。'
            }
        }

        $results.Add([pscustomobject]@{
            Index            = $idx
            Key              = $item.Key
            Name             = $item.Name
            Slug             = $BatchSlug
            Result           = $resStatus
            FailReason       = $resReason
            DurS             = $null
            Turns            = $null
            InTok            = $null
            OutTok           = $null
            CacheRead        = $null
            TraceFile        = $TraceFile
            Note             = $resNote
            Observation      = $resObs
            BootstrapInvoked = $false
            ReturnedHome     = $false
            BootstrapStatus  = ''
            ExitCode         = if ($resStatus -in @('success', 'paused')) { 0 } elseif ($resStatus -ceq 'skipped') { $null } else { 1 }
        })
    }

    # 防模型幻觉覆盖批级安全终态：若命中硬停但没有任何子项标为 fail，强制把最后一项非 skipped 项（兜底首项）记 fail
    if ($hardStopTriggered -and @($results | Where-Object { $_.Result -ceq 'fail' }).Count -eq 0 -and $results.Count -gt 0) {
        $targetIdx = $results.Count - 1
        for ($k = $results.Count - 1; $k -ge 0; $k--) {
            if ($results[$k].Result -cne 'skipped') {
                $targetIdx = $k
                break
            }
        }
        $results[$targetIdx].Result = 'fail'
        $results[$targetIdx].FailReason = $HardStopReason
        $results[$targetIdx].ExitCode = 1
        $results[$targetIdx].Observation = ConvertTo-DailyDesensitizedText -Text ("$($results[$targetIdx].Observation) [hard-stop-override:$HardStopReason]".Trim()) -MaxLength 400
    }

    # 若子项回报存在未知 key、重复越界或畸形 [ITEM 行且整体无 fail，fail-closed 拦截避免假绿
    if ($reportProtocolInvalid -and $results.Count -gt 0) {
        $protoDetail = "unexpected=$($unexpectedKeys.Count),dup=$($extraDuplicateKeys.Count),malformed=$malformedItemLines"
        $results[0].Note = ConvertTo-DailyDesensitizedText -Text "$($results[0].Note) | item_protocol_invalid($protoDetail)" -MaxLength 240
        if (@($results | Where-Object { $_.Result -ceq 'fail' }).Count -eq 0) {
            $results[0].Result = 'fail'
            $results[0].FailReason = 'invalid-item-report'
            $results[0].ExitCode = 1
        }
    }

    return $results.ToArray()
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
        [string]$GatewayLifecycle = '',
        [string]$SessionMode = 'per-task',
        [AllowNull()][object]$SessionTotals = $null
    )

    $resolvedBatchId = if ([string]::IsNullOrWhiteSpace($BatchId)) { "daily-$RunStamp-$Tag" } else { $BatchId }
    $resolvedLifecycle = if ([string]::IsNullOrWhiteSpace($GatewayLifecycle)) { 'unknown' } else { $GatewayLifecycle }
    $resolvedSessionMode = if ([string]::IsNullOrWhiteSpace($SessionMode)) { 'per-task' } else { $SessionMode }
    $totals = Get-DailySummaryTotals -Results $Results -SessionTotals $SessionTotals

    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("# 日常只读任务简报（$Tag）")
    $lines.Add('')
    $lines.Add("- 批次 ID：``$resolvedBatchId``（运行批次：``$RunStamp`` · 开始时间：``$StartedAtIso``）")
    $lines.Add("- 调度模式：``$Mode`` · ``session_mode=$resolvedSessionMode``（默认套餐仅覆盖已实测稳定项；候选项仍可通过显式 ``-Tasks`` 调度）")
    $lines.Add("- 网关生命周期：``$resolvedLifecycle``")
    if (-not [string]::IsNullOrWhiteSpace($Keyword)) {
        $safeKw = ConvertTo-DailyDesensitizedText -Text $Keyword -MaxLength 60
        $lines.Add("- 搜索关键词：``$safeKw``")
    }
    $lines.Add("- 编排参数：``timeout_min=$TimeoutMin`` · ``return_home_between_tasks=$ReturnHomeBetweenTasks`` · ``fail_fast=$FailFast`` · ``retry=never``")
    $lines.Add("- 执行汇总：总计 **$($totals.planned)**（成功 **$($totals.success)** · 暂停 **$($totals.paused)** · 失败 **$($totals.fail)** · 跳过 **$($totals.skipped)** · 未执行 **$($totals.not_executed)**），派单次数 **$($totals.dispatch_count)**，累计耗时 **$($totals.total_dur_s)s**，Token ``in=$($totals.total_in_tok) / uncached_in=$($totals.total_uncached_in_tok) / out=$($totals.total_out_tok)``")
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
        [string]$BatchId = '',
        [string]$SessionMode = 'per-task',
        [AllowNull()][object]$SessionTotals = $null
    )

    $resolvedBatchId = if ([string]::IsNullOrWhiteSpace($BatchId)) { "daily-$RunStamp-$Tag" } else { $BatchId }
    $resolvedLifecycle = if ([string]::IsNullOrWhiteSpace($GatewayLifecycle)) { 'unknown' } else { $GatewayLifecycle }
    $resolvedSessionMode = if ([string]::IsNullOrWhiteSpace($SessionMode)) { 'per-task' } else { $SessionMode }
    $totals = Get-DailySummaryTotals -Results $Results -SessionTotals $SessionTotals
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
        session_mode         = $resolvedSessionMode
        ok                   = [bool]$Ok
        gateway_lifecycle    = (ConvertTo-DailyDesensitizedText -Text $resolvedLifecycle)
        short_circuit_reason = $safeShortCircuit
        totals               = $totals
        items                = @($items.ToArray())
    }
}
