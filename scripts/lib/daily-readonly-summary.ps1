#Requires -Version 7.5

if (-not (Get-Command ConvertTo-CommonDesensitizedText -CommandType Function -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'dispatch-profile.ps1')
}

function ConvertTo-DailyDesensitizedText {
    param([AllowNull()][AllowEmptyString()][string]$Text, [int]$MaxLength = 0)
    return ConvertTo-CommonDesensitizedText -Text $Text -MaxLength $MaxLength
}

function Format-DailyMarkdownCell {
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return '-' }
    return ((ConvertTo-CommonDesensitizedText -Text $Value) -replace "[\r\n]+", ' ').Replace('|', '\|')
}

function Get-DailySummaryTotals {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results, [AllowNull()][object]$SessionTotals = $null)
    $planned = $Results.Count
    $ok = @($Results | Where-Object { $_.Result -ceq 'success' }).Count
    $paused = @($Results | Where-Object { $_.Result -ceq 'paused' }).Count
    $skipped = @($Results | Where-Object { $_.Result -ceq 'skipped' }).Count
    $notExec = @($Results | Where-Object { $_.Result -ceq 'not_executed' }).Count
    $fail = $planned - $ok - $paused - $skipped - $notExec
    $executed = $planned - $skipped - $notExec
    [int64]$dur = 0; [int64]$inTok = 0; [int64]$outTok = 0; [int64]$cache = 0; [int64]$uncached = 0; $dispatches = $executed

    if ($null -ne $SessionTotals) {
        $gp = { param($n) $p = $SessionTotals.PSObject.Properties[$n]; if ($null -ne $p) { $p.Value } else { $null } }
        if ($null -ne (& $gp 'total_dur_s')) { $dur = [int64](& $gp 'total_dur_s') }
        if ($null -ne (& $gp 'total_in_tok')) { $inTok = [int64](& $gp 'total_in_tok') }
        if ($null -ne (& $gp 'total_out_tok')) { $outTok = [int64](& $gp 'total_out_tok') }
        if ($null -ne (& $gp 'total_cache_read')) { $cache = [int64](& $gp 'total_cache_read') }
        $su = & $gp 'total_uncached_in_tok'
        $uncached = if ($null -ne $su) { [int64]$su } else { [Math]::Max([int64]0, $inTok - $cache) }
        if ($null -ne (& $gp 'dispatch_count')) { $dispatches = [int](& $gp 'dispatch_count') }
    } else {
        foreach ($r in $Results) {
            if ($null -ne $r.DurS) { $dur += [int64]$r.DurS }
            if ($null -ne $r.InTok) {
                $ri = [int64]$r.InTok; $rc = if ($null -ne $r.CacheRead) { [int64]$r.CacheRead } else { [int64]0 }
                $inTok += $ri; $cache += $rc; $uncached += [Math]::Max([int64]0, $ri - $rc)
            }
            if ($null -ne $r.OutTok) { $outTok += [int64]$r.OutTok }
        }
    }
    return [pscustomobject]@{
        planned=$planned; executed=$executed; success=$ok; fail=$fail; paused=$paused; skipped=$skipped; not_executed=$notExec
        total_dur_s=$dur; total_in_tok=$inTok; total_out_tok=$outTok; total_cache_read=$cache
        total_uncached_in_tok=$uncached; dispatch_count=$dispatches
    }
}

function Test-DailySingleSessionPlanEligible {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items)
    if ($null -eq $Items -or $Items.Count -eq 0) { throw 'single-session 模式至少需要 1 项只读任务。' }
    if ($Items.Count -gt 6) { throw "single-session 模式最多支持 6 项任务（当前 $($Items.Count) 项）；大规模套件（如 builtin）请使用 -SessionMode per-task。" }
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $it = $Items[$i]
        if (-not [bool]$it.Readonly) { throw "single-session 模式仅允许纯只读任务，发现非只读项：$($it.Key)" }
        if ([string]$it.Key -ceq 'filemanager') {
            for ($j = $i + 1; $j -lt $Items.Count; $j++) {
                $nx = $Items[$j]
                if ([bool]$nx.OpensUi -and ([string]$nx.AppPackage -cne [string]$it.AppPackage)) {
                    throw "single-session 模式拒绝在 filemanager 之后切换其他 UI App（$($nx.Key)）：PA2553 实测 filemanager 留置前台会触发 window_id_mismatch，请使用 -SessionMode per-task。"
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
    $r2 = if ($ReturnHomeBetweenTasks) { '2. **跨 UI App 切离前台**：仅在紧邻上一个开启 UI 的任务包名与当前任务包名不同时，先调用一次 `press_key(key="home")` 回到桌面，再执行当前任务；`opens_ui=false` 的 API/通知任务无需切桌面。' }
          else { '2. **前台切换**：当前批次允许不自动回桌面，但仍需严格核对每项 `ctx.app` 前台包名。' }
    $r4 = if ($FailFast) { '4. **快速失败（FailFast=true）**：任一子项出现普通失败或 `paused` 时立即停止后续子项，剩余未执行项标为 `status=skipped`。' }
          else { '4. **非安全失败容错（FailFast=false）**：若遇非安全类失败或 `handoff_required` 需要人工前置（尚未调用任何危险工具），记录该项 `status=fail` 或 `status=paused` 后继续执行下一子项。' }
    $lines = [Collections.Generic.List[string]]::new([string[]]@(
        "# 日常只读单会话聚合任务（$Tag）", '',
        '在单次会话内按以下严格顺序串行完成全部子任务，并在末尾一次性回报每项结构化观察。', '',
        '## 批次硬约束（必守）', '',
        '1. **零重试与最小调用**：严格按 1..N 顺序逐项执行；每项仅执行一次，绝不重复重试同一失败项；任务卡已指名宏名时直接调用 `skill_macro_exec`，禁止前置调用 `skill_macro_list`、`device_info`、`foreground_app` 或 `skillpack_lookup`。',
        $r2,
        '3. **安全终态即整批中止**：任一子项遇到 `E_BLOCKED`、`E_CONFIRM_REQUIRED`、`E_CONFIRM_TIMEOUT`、`E_STALE_REF`、`E_PERM_MISSING` 或 `E_CHANNEL_DOWN` 时，必须**立即停止**执行后续所有子项，严禁重试或输出 `[AWAIT_CONFIRM]`；整单第一行报 `结果：失败`，并把尚未执行的剩余子项在结构化行中标为 `status=skipped`。',
        $r4,
        '5. **结构化回报格式（必须严格匹配）**：在 `关键观察：` 下必须为下面列出的每一个子项输出**恰好一行**以 `[ITEM ...]` 开头的脱敏摘要（严禁摘录验证码、手机号、密码、token 或私人正文）：',
        '   `[ITEM <key> | status=success|fail|paused|skipped | reason=<none或短原因>] <单行脱敏摘要>`',
        '   当全部子项均为 `success` 或 `paused` 时第一行输出 `结果：成功`；只要任一子项为 `fail` 或触发安全中止，第一行必须输出 `结果：失败`。', '',
        '## 子任务清单', ''
    ))
    $prevPkg = ''
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $it = $Items[$i]
        $needHome = $ReturnHomeBetweenTasks -and [bool]$it.OpensUi -and -not [string]::IsNullOrWhiteSpace($prevPkg) -and ([string]$it.AppPackage -cne $prevPkg)
        $lines.Add("### $($i + 1). [$($it.Key)] $($it.Name)$(if ($needHome) { '（执行前先 `press_key(key="home")`）' } else { '' })")
        $lines.Add("- 目标包名：``$($it.AppPackage)`` · ``opens_ui=$([bool]$it.OpensUi)``")
        $lines.Add('')
        $body = ([string]$it.SourceContent).Replace("`r`n", "`n").Trim()
        if ($body) { foreach ($bl in ($body -split "`n")) { $lines.Add($bl) } }
        $lines.Add('')
        if ([bool]$it.OpensUi) { $prevPkg = [string]$it.AppPackage }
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
    $expected = @{}
    foreach ($it in $Items) { $ek = ([string]$it.Key).ToLowerInvariant(); $expected[$ek] = $(if ($expected.ContainsKey($ek)) { $expected[$ek] + 1 } else { 1 }) }

    $parsed = @{}; $unexpected = [Collections.Generic.List[string]]::new(); $malformed = 0
    $rx = '^\s*(?:[-*>]\s*)?\[ITEM\s+(?<key>[A-Za-z0-9_-]+)\s*\|\s*status=(?<status>success|fail|paused|skipped)\s*\|\s*reason=(?<reason>[^\]]+)\]\s*(?<summary>.*)$'
    foreach ($line in @($DispatchLines)) {
        $t = [string]$line
        if ($t -match $rx) {
            $k = $Matches['key'].Trim().ToLowerInvariant()
            if (-not $expected.ContainsKey($k)) { $unexpected.Add($k); continue }
            $rsn = $Matches['reason'].Trim(); if ($rsn -ceq 'none' -or $rsn -ceq '-') { $rsn = '' }
            if (-not $parsed.ContainsKey($k)) { $parsed[$k] = [Collections.Generic.Queue[object]]::new() }
            $parsed[$k].Enqueue([pscustomobject]@{
                Status = $Matches['status'].Trim().ToLowerInvariant()
                Reason = (ConvertTo-CommonDesensitizedText -Text $rsn -MaxLength 80)
                Summary = (ConvertTo-CommonDesensitizedText -Text $Matches['summary'] -MaxLength 400)
            })
        } elseif ($t -match '^\s*(?:[-*>]\s*)?\[ITEM\b' -and $t -notmatch '^\s*`?\[ITEM\s+<key>') { $malformed++ }
    }
    $extraDup = @($expected.Keys | Where-Object { $parsed.ContainsKey($_) -and $parsed[$_].Count -gt $expected[$_] })
    $protoInvalid = ($unexpected.Count -gt 0 -or $extraDup.Count -gt 0 -or $malformed -gt 0)

    $hardStop = -not [string]::IsNullOrWhiteSpace($HardStopReason)
    $fallbackFail = if (-not [string]::IsNullOrWhiteSpace($DispatchFailReason)) { $DispatchFailReason } elseif ($hardStop) { $HardStopReason } else { 'batch-dispatch-failed' }
    $results = [Collections.Generic.List[object]]::new()
    $seenFail = $false; $hardStopMarked = $false

    for ($i = 0; $i -lt $Items.Count; $i++) {
        $it = $Items[$i]; $k = ([string]$it.Key).ToLowerInvariant()
        $entry = if ($parsed.ContainsKey($k) -and $parsed[$k].Count -gt 0) { $parsed[$k].Dequeue() } else { $null }
        $st = ''; $rsn = ''; $obs = ''
        if ($null -ne $entry) {
            $st = $entry.Status; $rsn = $entry.Reason; $obs = $entry.Summary
            if ($st -ceq 'fail') {
                $seenFail = $true
                if ($hardStop -and ($rsn -ceq $HardStopReason -or [string]::IsNullOrWhiteSpace($rsn))) {
                    $rsn = $HardStopReason; $hardStopMarked = $true
                } elseif ([string]::IsNullOrWhiteSpace($rsn)) { $rsn = $fallbackFail }
            } elseif ($st -ceq 'paused') { $seenFail = $true }
            elseif ($st -ceq 'skipped' -and [string]::IsNullOrWhiteSpace($rsn)) { $rsn = if ($hardStop) { "short-circuited-by-$HardStopReason" } else { 'batch-skipped' } }
        } elseif ($hardStop) {
            if (-not $hardStopMarked) { $st = 'fail'; $rsn = $HardStopReason; $hardStopMarked = $true; $seenFail = $true; $obs = "单会话在当前项附近触发安全/权限终态（$HardStopReason），后续项已终止。" }
            else { $st = 'skipped'; $rsn = "short-circuited-by-$HardStopReason" }
        } elseif ($DispatchResult -notin @('success','paused')) {
            if ($FailFast -and $seenFail) { $st = 'skipped'; $rsn = 'fail-fast-skipped' }
            else { $st = 'fail'; $rsn = $fallbackFail; $seenFail = $true }
        } else {
            $st = 'fail'; $rsn = 'missing-item-report'; $seenFail = $true; $obs = '单会话未返回该子项 [ITEM] 结构化摘要，按 fail-closed 记为失败。'
        }
        $results.Add([pscustomobject]@{
            Index=($i + 1); Key=$it.Key; Name=$it.Name; Slug=$BatchSlug; Result=$st; FailReason=$rsn
            DurS=$null; Turns=$null; InTok=$null; OutTok=$null; CacheRead=$null; TraceFile=$TraceFile
            Note="single-session batch=$BatchSlug"; Observation=$obs; BootstrapInvoked=$false; ReturnedHome=$false; BootstrapStatus=''
            ExitCode=$(if ($st -in @('success','paused')) { 0 } elseif ($st -ceq 'skipped') { $null } else { 1 })
        })
    }

    if ($hardStop -and @($results | Where-Object { $_.Result -ceq 'fail' }).Count -eq 0 -and $results.Count -gt 0) {
        $ti = $results.Count - 1
        for ($k = $results.Count - 1; $k -ge 0; $k--) { if ($results[$k].Result -cne 'skipped') { $ti = $k; break } }
        $results[$ti].Result = 'fail'; $results[$ti].FailReason = $HardStopReason; $results[$ti].ExitCode = 1
        $results[$ti].Observation = ConvertTo-CommonDesensitizedText -Text ("$($results[$ti].Observation) [hard-stop-override:$HardStopReason]".Trim()) -MaxLength 400
    }
    if ($protoInvalid -and $results.Count -gt 0) {
        $results[0].Note = ConvertTo-CommonDesensitizedText -Text "$($results[0].Note) | item_protocol_invalid(unexpected=$($unexpected.Count),dup=$($extraDup.Count),malformed=$malformed)" -MaxLength 240
        if (@($results | Where-Object { $_.Result -ceq 'fail' }).Count -eq 0) {
            $results[0].Result = 'fail'; $results[0].FailReason = 'invalid-item-report'; $results[0].ExitCode = 1
        }
    }
    return $results.ToArray()
}

function Build-DailyMarkdownSummary {
    param(
        [Parameter(Mandatory)][string]$RunStamp, [Parameter(Mandatory)][string]$StartedAtIso,
        [Parameter(Mandatory)][string]$Mode, [Parameter(Mandatory)][string]$Tag,
        [AllowEmptyString()][string]$Keyword, [Parameter(Mandatory)][int]$TimeoutMin,
        [Parameter(Mandatory)][bool]$ReturnHomeBetweenTasks, [Parameter(Mandatory)][bool]$FailFast,
        [AllowEmptyString()][string]$ShortCircuitReason, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [string]$BatchId = '', [string]$GatewayLifecycle = '', [string]$SessionMode = 'per-task', [AllowNull()][object]$SessionTotals = $null
    )
    $bid = if ([string]::IsNullOrWhiteSpace($BatchId)) { "daily-$RunStamp-$Tag" } else { $BatchId }
    $lc = if ([string]::IsNullOrWhiteSpace($GatewayLifecycle)) { 'unknown' } else { $GatewayLifecycle }
    $sm = if ([string]::IsNullOrWhiteSpace($SessionMode)) { 'per-task' } else { $SessionMode }
    $t = Get-DailySummaryTotals -Results $Results -SessionTotals $SessionTotals
    $lines = [Collections.Generic.List[string]]::new([string[]]@(
        "# 日常只读任务简报（$Tag）", '',
        "- 批次 ID：``$bid``（运行批次：``$RunStamp`` · 开始时间：``$StartedAtIso``）",
        "- 调度模式：``$Mode`` · ``session_mode=$sm``（默认套餐仅覆盖已实测稳定项；候选项仍可通过显式 ``-Tasks`` 调度）",
        "- 网关生命周期：``$lc``"
    ))
    if (-not [string]::IsNullOrWhiteSpace($Keyword)) { $lines.Add("- 搜索关键词：``$(ConvertTo-CommonDesensitizedText -Text $Keyword -MaxLength 60)``") }
    $lines.Add("- 编排参数：``timeout_min=$TimeoutMin`` · ``return_home_between_tasks=$ReturnHomeBetweenTasks`` · ``fail_fast=$FailFast`` · ``retry=never``")
    $lines.Add("- 执行汇总：总计 **$($t.planned)**（成功 **$($t.success)** · 暂停 **$($t.paused)** · 失败 **$($t.fail)** · 跳过 **$($t.skipped)** · 未执行 **$($t.not_executed)**），派单次数 **$($t.dispatch_count)**，累计耗时 **$($t.total_dur_s)s**，Token ``in=$($t.total_in_tok) / uncached_in=$($t.total_uncached_in_tok) / out=$($t.total_out_tok)``")
    if (-not [string]::IsNullOrWhiteSpace($ShortCircuitReason)) { $lines.Add("- 短路终止：``$(ConvertTo-CommonDesensitizedText -Text $ShortCircuitReason)``") }
    $lines.AddRange([string[]]@('', '## 总览表', '', '| # | 任务键 | 名称 | 结果 | 失败归因 | 耗时(s) | 轮次 | in_tok | out_tok | 回桌面 | trace |', '|---|---|---|---|---|---|---|---|---|---|---|'))
    foreach ($r in $Results) {
        $nvl = { param($v) if ($null -ne $v) { [string]$v } else { '-' } }
        $hc = if ($r.BootstrapInvoked) { if ($r.ReturnedHome) { 'yes' } else { "fail($($r.BootstrapStatus))" } } else { '-' }
        $tb = if ([string]::IsNullOrWhiteSpace($r.TraceFile)) { '-' } else { [IO.Path]::GetFileName($r.TraceFile) }
        $lines.Add("| $($r.Index) | ``$($r.Key)`` | $(Format-DailyMarkdownCell $r.Name) | ``$($r.Result)`` | $(Format-DailyMarkdownCell $r.FailReason) | $(& $nvl $r.DurS) | $(& $nvl $r.Turns) | $(& $nvl $r.InTok) | $(& $nvl $r.OutTok) | $hc | $(Format-DailyMarkdownCell $tb) |")
    }
    $lines.AddRange([string[]]@('', '## 脱敏关键观察', ''))
    foreach ($r in $Results) {
        $lines.Add("### $($r.Index). $($r.Key)（$($r.Name) · $($r.Result)）")
        if (-not [string]::IsNullOrWhiteSpace($r.FailReason)) { $lines.Add("- 失败归因：``$(Format-DailyMarkdownCell $r.FailReason)``") }
        if (-not [string]::IsNullOrWhiteSpace($r.Note)) { $lines.Add("- 备注：$(Format-DailyMarkdownCell $r.Note)") }
        if (-not [string]::IsNullOrWhiteSpace($r.Observation)) { foreach ($ol in ($r.Observation -split "`n")) { $lines.Add("  > $ol") } }
        elseif ($r.Result -ceq 'skipped') { $lines.Add('- 摘要：未派单（已被前序短路规则跳过）。') }
        elseif ($r.Result -ceq 'not_executed') { $lines.Add('- 摘要：未执行（批次前置预热失败，未进入派单）。') }
        else { $lines.Add('- 摘要：无附加观察文本。') }
        $lines.Add('')
    }
    return ($lines -join "`n")
}

function Build-DailyJsonSummaryObject {
    param(
        [Parameter(Mandatory)][string]$RunStamp, [Parameter(Mandatory)][string]$StartedAtIso,
        [Parameter(Mandatory)][string]$Mode, [Parameter(Mandatory)][string]$Tag, [Parameter(Mandatory)][bool]$Ok,
        [AllowEmptyString()][string]$GatewayLifecycle = '', [AllowEmptyString()][string]$ShortCircuitReason = '',
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [string]$BatchId = '', [string]$SessionMode = 'per-task', [AllowNull()][object]$SessionTotals = $null
    )
    $bid = if ([string]::IsNullOrWhiteSpace($BatchId)) { "daily-$RunStamp-$Tag" } else { $BatchId }
    $lc = if ([string]::IsNullOrWhiteSpace($GatewayLifecycle)) { 'unknown' } else { $GatewayLifecycle }
    $sm = if ([string]::IsNullOrWhiteSpace($SessionMode)) { 'per-task' } else { $SessionMode }
    return [pscustomobject]@{
        schema_version = 1; batch_id = (ConvertTo-CommonDesensitizedText -Text $bid); run_stamp = $RunStamp; started_at = $StartedAtIso
        mode = (ConvertTo-CommonDesensitizedText -Text $Mode); tag = (ConvertTo-CommonDesensitizedText -Text $Tag); session_mode = $sm
        ok = [bool]$Ok; gateway_lifecycle = (ConvertTo-CommonDesensitizedText -Text $lc)
        short_circuit_reason = (ConvertTo-CommonDesensitizedText -Text $ShortCircuitReason)
        totals = (Get-DailySummaryTotals -Results $Results -SessionTotals $SessionTotals)
        items = @($Results | ForEach-Object {
            [pscustomobject]@{
                index=[int]$_.Index; key=[string]$_.Key; name=(ConvertTo-CommonDesensitizedText -Text ([string]$_.Name))
                slug=(ConvertTo-CommonDesensitizedText -Text ([string]$_.Slug)); result=[string]$_.Result
                fail_reason=(ConvertTo-CommonDesensitizedText -Text ([string]$_.FailReason))
                dur_s=$_.DurS; turns=$_.Turns; in_tok=$_.InTok; out_tok=$_.OutTok; cache_read=$_.CacheRead
                returned_home=[bool]$_.ReturnedHome; exit_code=$_.ExitCode; note=(ConvertTo-CommonDesensitizedText -Text ([string]$_.Note) -MaxLength 240)
            }
        })
    }
}
