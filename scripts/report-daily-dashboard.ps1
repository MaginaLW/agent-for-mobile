#Requires -Version 7.5
<#
日常只读健康与额度仪表盘（纯只读），分离 batches 与 attempts 聚合统计。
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

$_cliIsDirect = ($MyInvocation.InvocationName -ne '.')
$_cliBoundDays = $PSBoundParameters.ContainsKey('Days')
$_cli = @{ Days=$Days; Since=$Since; Brain=$Brain; LedgerPath=$LedgerPath; TracesDir=$TracesDir; Json=[bool]$Json; OutputPath=$OutputPath; ReferenceDate=$ReferenceDate }

if (-not (Get-Command Get-LedgerReportData -CommandType Function -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot 'report-ledger.ps1') }
if (-not (Get-Command ConvertTo-DailyDesensitizedText -CommandType Function -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot 'lib\daily-readonly-summary.ps1') }

function Get-DashboardSafeInt64([object]$Obj, [string]$Name, [int64]$Default = 0) {
    $p = $Obj.PSObject.Properties[$Name]; if ($null -eq $p -or $null -eq $p.Value) { return $Default }
    [int64]$v = 0
    if ([int64]::TryParse([string]$p.Value, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return $Default
}

function Get-DashboardBatchDate([object]$BatchObj, [string]$FileName) {
    $p1 = $BatchObj.PSObject.Properties['started_at']
    if ($null -ne $p1 -and ([string]$p1.Value).Trim() -match '^(\d{4}-\d{2}-\d{2})') { return $Matches[1] }
    $p2 = $BatchObj.PSObject.Properties['run_stamp']
    if ($null -ne $p2 -and ([string]$p2.Value).Trim() -match '^(\d{4})(\d{2})(\d{2})(?:-|$)') { return "$($Matches[1])-$($Matches[2])-$($Matches[3])" }
    if ($FileName -match '^daily-(\d{4})(\d{2})(\d{2})-') { return "$($Matches[1])-$($Matches[2])-$($Matches[3])" }
    return ''
}

function Get-DailyDashboardData {
    [CmdletBinding()]
    param([ValidateRange(1, 365)][int]$Days = 7, [string]$Since = '', [string]$Brain = 'codex',
          [string]$LedgerPath = '', [string]$TracesDir = '', [Nullable[DateTime]]$ReferenceDate = $null)
    if ($PSBoundParameters.ContainsKey('Days') -and -not [string]::IsNullOrWhiteSpace($Since)) { throw '不能同时指定 -Days 与 -Since，请二选一。' }
    $ref = if ($null -ne $ReferenceDate) { [DateTime]$ReferenceDate } else { [DateTime]::Now }
    $hasSince = -not [string]::IsNullOrWhiteSpace($Since)
    if ($hasSince) {
        $st = $Since.Trim()
        if ($st -notmatch '^\d{4}-\d{2}-\d{2}$') { throw "Since 日期格式须为 YYYY-MM-DD：$Since" }
        $dt = [DateTime]::MinValue
        if (-not [DateTime]::TryParseExact($st, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$dt)) { throw "Since 日期无效：$Since" }
        $winSince = $st; $winDays = [Math]::Max(0, [int][Math]::Floor(($ref.Date - $dt.Date).TotalDays) + 1)
    } else {
        $winSince = $ref.Date.AddDays(-($Days - 1)).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture); $winDays = $Days
    }

    $repoRoot = Split-Path $PSScriptRoot -Parent
    $resLedger = if ($LedgerPath) { $LedgerPath } else { Join-Path $repoRoot 'docs\runs\ledger.csv' }
    $resTraces = if ($TracesDir) { $TracesDir } else { Join-Path $repoRoot 'docs\runs\traces' }
    $ledgerData = if (Test-Path -LiteralPath $resLedger -PathType Leaf) {
        if ($hasSince) { Get-LedgerReportData -Path $resLedger -SinceDate $winSince -BrainFilter $Brain -Period 'daily' -ReferenceDate $ref }
        else { Get-LedgerReportData -Path $resLedger -RecentDays $Days -BrainFilter $Brain -Period 'daily' -ReferenceDate $ref }
    } else {
        [pscustomobject]@{ since=$winSince; recent_days=$(if ($hasSince) { 0 } else { $Days }); brain=$Brain; total_rows=0; matched_rows=0; overall=(Get-LedgerGroupStats -Name 'overall' -Rows @()); categories=@(); macro_breakdown=@(); stage_breakdown=@(); period_breakdown=@(); fail_reasons=@() }
    }

    $valid = [Collections.Generic.List[object]]::new(); $bad = [Collections.Generic.List[string]]::new()
    $gp = { param($o,$k,$def='') $p = $o.PSObject.Properties[$k]; if ($null -ne $p -and $null -ne $p.Value) { [string]$p.Value } else { $def } }
    if (Test-Path -LiteralPath $resTraces -PathType Container) {
        foreach ($f in @(Get-ChildItem -LiteralPath $resTraces -Filter 'daily-*.json' -File | Sort-Object Name)) {
            $bn = [IO.Path]::GetFileName($f.FullName)
            if ($bn -match '^daily-(\d{4})(\d{2})(\d{2})-' -and "$($Matches[1])-$($Matches[2])-$($Matches[3])" -lt $winSince) { continue }
            $parsed = $null
            try { $raw = [IO.File]::ReadAllText($f.FullName, [Text.UTF8Encoding]::new($false, $true)); if ([string]::IsNullOrWhiteSpace($raw)) { throw 'empty' }; $parsed = $raw | ConvertFrom-Json -Depth 10 }
            catch { $bad.Add($bn); continue }
            $isObj = ($null -ne $parsed -and $parsed -isnot [string] -and $parsed -isnot [Array])
            $vNum = 0; $vp = if ($isObj) { $parsed.PSObject.Properties['schema_version'] } else { $null }
            $tp = if ($isObj) { $parsed.PSObject.Properties['totals'] } else { $null }
            $bp = if ($isObj) { $parsed.PSObject.Properties['batch_id'] } else { $null }
            if ($null -eq $vp -or -not [int]::TryParse([string]$vp.Value, [ref]$vNum) -or $vNum -ne 1 -or
                $null -eq $tp -or $null -eq $tp.Value -or $tp.Value -is [string] -or $tp.Value -is [Array] -or
                $null -eq $bp -or [string]::IsNullOrWhiteSpace([string]$bp.Value)) { $bad.Add($bn); continue }
            $bDate = Get-DashboardBatchDate $parsed $bn
            if ([string]::IsNullOrWhiteSpace($bDate)) { $bad.Add($bn); continue }
            if ($bDate -lt $winSince) { continue }
            $t = $tp.Value; $execV = Get-DashboardSafeInt64 $t 'executed'
            $dp = $t.PSObject.Properties['dispatch_count']; $up = $t.PSObject.Properties['total_uncached_in_tok']
            $smRaw = & $gp $parsed 'session_mode' 'per-task'
            $valid.Add([pscustomobject]@{
                batch_id=(ConvertTo-DailyDesensitizedText -Text ([string]$bp.Value)); run_stamp=(& $gp $parsed 'run_stamp')
                started_at=(& $gp $parsed 'started_at' $bDate); mode=(ConvertTo-DailyDesensitizedText -Text (& $gp $parsed 'mode'))
                tag=(ConvertTo-DailyDesensitizedText -Text (& $gp $parsed 'tag'))
                session_mode=(ConvertTo-DailyDesensitizedText -Text $(if ([string]::IsNullOrWhiteSpace($smRaw)) { 'per-task' } else { $smRaw }))
                ok=($null -ne $parsed.PSObject.Properties['ok'] -and [bool]$parsed.ok)
                gateway_lifecycle=(ConvertTo-DailyDesensitizedText -Text (& $gp $parsed 'gateway_lifecycle' 'unknown'))
                short_circuit_reason=(ConvertTo-DailyDesensitizedText -Text (& $gp $parsed 'short_circuit_reason'))
                planned=(Get-DashboardSafeInt64 $t 'planned'); executed=$execV
                dispatch_count=$(if ($null -ne $dp -and $null -ne $dp.Value) { Get-DashboardSafeInt64 $t 'dispatch_count' } else { $execV })
                success=(Get-DashboardSafeInt64 $t 'success'); fail=(Get-DashboardSafeInt64 $t 'fail')
                paused=(Get-DashboardSafeInt64 $t 'paused'); skipped=(Get-DashboardSafeInt64 $t 'skipped')
                not_executed=(Get-DashboardSafeInt64 $t 'not_executed'); total_dur_s=(Get-DashboardSafeInt64 $t 'total_dur_s')
                total_in_tok=(Get-DashboardSafeInt64 $t 'total_in_tok')
                total_uncached_in_tok=$(if ($null -ne $up -and $null -ne $up.Value) { Get-DashboardSafeInt64 $t 'total_uncached_in_tok' } else { $null })
                total_out_tok=(Get-DashboardSafeInt64 $t 'total_out_tok')
            })
        }
    }

    $totB = $valid.Count; $okB = @($valid | Where-Object ok).Count; $scB = @($valid | Where-Object { $_.short_circuit_reason }).Count
    [int64]$tPl = 0; [int64]$tEx = 0; [int64]$tNe = 0; [int64]$tDi = 0; [int64]$tIn = 0; [int64]$tUnc = 0; $hasUnc = $false
    foreach ($b in $valid) {
        $tPl += $b.planned; $tEx += $b.executed; $tNe += $b.not_executed; $tDi += $b.dispatch_count; $tIn += $b.total_in_tok
        if ($null -ne $b.total_uncached_in_tok) { $hasUnc = $true; $tUnc += [int64]$b.total_uncached_in_tok }
    }
    $recent = @($valid | Sort-Object -Property @{Expression={$_.started_at};Descending=$true}, @{Expression={$_.run_stamp};Descending=$true}, @{Expression={$_.batch_id};Descending=$true} |
        Select-Object -First 10 -Property * -ExcludeProperty run_stamp)
    $ov = $ledgerData.overall
    return [pscustomobject]@{
        schema_version=1; since=$winSince; days=$winDays; brain=$Brain; reference_date=$ref.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        batches=[pscustomobject]@{
            total_batches=$totB; ok_batches=$okB; failed_batches=($totB - $okB); short_circuited_batches=$scB
            total_planned_items=$tPl; total_executed_items=$tEx; total_not_executed_items=$tNe; total_dispatch_count=$tDi
            total_in_tok=$tIn; total_uncached_in_tok=$(if ($hasUnc) { $tUnc } else { $null })
            batch_success_rate_pct=$(if ($totB -gt 0) { [Math]::Round(($okB * 100.0) / $totB, 1) } else { 0.0 })
            malformed_batch_files=@($bad | Sort-Object | ForEach-Object { ConvertTo-DailyDesensitizedText -Text $_ })
            recent_batches=$recent
        }
        attempts=[pscustomobject]@{
            runs=$ov.runs; success=$ov.success; fail=$ov.fail; paused=$ov.paused; timeout=$ov.timeout; preflight_fail=$ov.preflight_fail
            policy_refusal=$ov.policy_refusal; runtime_failure=$ov.runtime_failure; unknown_interrupted=$ov.unknown_interrupted
            success_rate_pct=$ov.success_rate_pct; operational_success_rate_pct=$ov.operational_success_rate_pct
            total_in_tok=$ov.total_in_tok; total_out_tok=$ov.total_out_tok; total_cache_read=$ov.total_cache_read; total_uncached_in_tok=$ov.total_uncached_in_tok
            avg_in_tok=$ov.avg_in_tok; avg_uncached_in_tok=$ov.avg_uncached_in_tok; avg_cache_hit_pct=$ov.avg_cache_hit_pct
            daily_trend=@($ledgerData.period_breakdown); macro_breakdown=@($ledgerData.macro_breakdown); stage_breakdown=@($ledgerData.stage_breakdown)
            top_fail_reasons=@($ledgerData.fail_reasons | Select-Object -First 10 | ForEach-Object { [pscustomobject]@{ fail_reason=(ConvertTo-DailyDesensitizedText -Text ([string]$_.fail_reason)); count=[int]$_.count } })
        }
    }
}

function Format-DailyDashboardMarkdown([Parameter(Mandatory)][object]$Dashboard) {
    $b = $Dashboard.batches; $a = $Dashboard.attempts
    $nvl = { param($v,$sfx='') if ($null -ne $v) { "$v$sfx" } else { '-' } }
    $lines = [Collections.Generic.List[string]]::new([string[]]@(
        '# 日常只读健康与额度仪表盘', '',
        "- 统计窗口：``since=$($Dashboard.since)`` · ``days=$($Dashboard.days)`` · ``brain=$($Dashboard.brain)`` · ``reference_date=$($Dashboard.reference_date)``", '',
        '## 批次健康（batches）', '',
        "- 批次汇总：总计 **$($b.total_batches)**（成功 **$($b.ok_batches)** · 失败 **$($b.failed_batches)** · 短路 **$($b.short_circuited_batches)** · 成功率 **$($b.batch_success_rate_pct)%**）",
        "- 编排条目：planned **$($b.total_planned_items)** · executed **$($b.total_executed_items)** · not_executed **$($b.total_not_executed_items)**"
    ))
    if ($b.malformed_batch_files.Count -gt 0) {
        $badList = ($b.malformed_batch_files | ForEach-Object { "``$(Format-DailyMarkdownCell $_)``" }) -join ', '
        $lines.Add("- 损坏或版本不兼容的批次 JSON（$($b.malformed_batch_files.Count)）：$badList")
    }
    if ($b.recent_batches.Count -gt 0) {
        $lines.AddRange([string[]]@('', '| batch_id | mode | session_mode | ok | planned | executed | dispatches | lifecycle | short_circuit | in_tok | uncached_in |', '|---|---|---|---|---|---|---|---|---|---|---|'))
        foreach ($rb in $b.recent_batches) {
            $lines.Add("| ``$(Format-DailyMarkdownCell $rb.batch_id)`` | ``$(Format-DailyMarkdownCell $rb.mode)`` | ``$(Format-DailyMarkdownCell $rb.session_mode)`` | $(if ($rb.ok) { 'true' } else { 'false' }) | $($rb.planned) | $($rb.executed) | $($rb.dispatch_count) | ``$(Format-DailyMarkdownCell $rb.gateway_lifecycle)`` | $(Format-DailyMarkdownCell $rb.short_circuit_reason) | $($rb.total_in_tok) | $(& $nvl $rb.total_uncached_in_tok) |")
        }
    } else { $lines.Add('- 近期批次：暂无符合窗口的 schema_version=1 批次 JSON。') }

    $lines.AddRange([string[]]@(
        '', '## 派单尝试与额度（attempts）', '',
        "- 尝试汇总：runs **$($a.runs)**（success **$($a.success)** · fail **$($a.fail)** · paused **$($a.paused)** · timeout **$($a.timeout)** · preflight_fail **$($a.preflight_fail)** · 总成功率 **$($a.success_rate_pct)%** · 排除策略拒绝运行成功率 **$($a.operational_success_rate_pct)%**）",
        "- 失败分层：``policy_refusal=$($a.policy_refusal)`` · ``runtime_failure=$($a.runtime_failure)`` · ``unknown_interrupted=$($a.unknown_interrupted)``",
        "- Token 额度：``total_in=$($a.total_in_tok)`` · ``total_uncached_in=$($a.total_uncached_in_tok)`` · ``total_out=$($a.total_out_tok)`` · ``avg_in=$(& $nvl $a.avg_in_tok)`` · ``avg_uncached_in=$(& $nvl $a.avg_uncached_in_tok)`` · ``avg_cache_hit=$(& $nvl $a.avg_cache_hit_pct '%')``"
    ))
    if ($a.daily_trend.Count -gt 0) {
        $lines.AddRange([string[]]@('', '### 每日趋势', '', '| date | runs | success | fail | paused | timeout | success_rate_pct | total_in_tok | total_out_tok |', '|---|---|---|---|---|---|---|---|---|'))
        foreach ($d in $a.daily_trend) { $lines.Add("| $($d.category) | $($d.runs) | $($d.success) | $($d.fail) | $($d.paused) | $($d.timeout) | $($d.success_rate_pct) | $($d.total_in_tok) | $($d.total_out_tok) |") }
    }
    if ($a.macro_breakdown.Count -gt 0) {
        $lines.AddRange([string[]]@('', '### 宏细分', '', '| category | runs | success | fail | paused | success_rate_pct | avg_in_tok | avg_cache_hit_pct |', '|---|---|---|---|---|---|---|---|'))
        foreach ($m in $a.macro_breakdown) { $lines.Add("| $($m.category) | $($m.runs) | $($m.success) | $($m.fail) | $($m.paused) | $($m.success_rate_pct) | $(& $nvl $m.avg_in_tok) | $(& $nvl $m.avg_cache_hit_pct) |") }
    }
    if ($a.stage_breakdown.Count -gt 0) {
        $lines.AddRange([string[]]@('', '### 阶段细分', '', '| stage | runs | success | fail | paused | success_rate_pct | avg_in_tok |', '|---|---|---|---|---|---|---|'))
        foreach ($s in $a.stage_breakdown) { $lines.Add("| $($s.category) | $($s.runs) | $($s.success) | $($s.fail) | $($s.paused) | $($s.success_rate_pct) | $(& $nvl $s.avg_in_tok) |") }
    }
    if ($a.top_fail_reasons.Count -gt 0) {
        $lines.AddRange([string[]]@('', '### Top 失败原因', '', '| fail_reason | count |', '|---|---|'))
        foreach ($fr in $a.top_fail_reasons) { $lines.Add("| $(Format-DailyMarkdownCell $fr.fail_reason) | $($fr.count) |") }
    }
    return ($lines -join "`n")
}

if ($_cliIsDirect) {
    if ($_cliBoundDays -and -not [string]::IsNullOrWhiteSpace($_cli.Since)) { throw '不能同时指定 -Days 与 -Since，请二选一。' }
    $cp = @{ Since=$_cli.Since; Brain=$_cli.Brain; LedgerPath=$_cli.LedgerPath; TracesDir=$_cli.TracesDir; ReferenceDate=$_cli.ReferenceDate }
    if ($_cliBoundDays -or [string]::IsNullOrWhiteSpace($_cli.Since)) { $cp['Days'] = $_cli.Days }
    $dash = Get-DailyDashboardData @cp
    $outText = if ($_cli.Json) { $dash | ConvertTo-Json -Depth 8 } else { Format-DailyDashboardMarkdown -Dashboard $dash }
    if (-not [string]::IsNullOrWhiteSpace($_cli.OutputPath)) {
        $od = Split-Path -Parent $_cli.OutputPath; if ($od) { New-Item -ItemType Directory -Force -Path $od | Out-Null }
        [IO.File]::WriteAllText($_cli.OutputPath, $outText + "`n", [Text.UTF8Encoding]::new($false))
    }
    Write-Output $outText
}
