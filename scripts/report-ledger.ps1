#Requires -Version 7.5
<#
只读聚合 docs/runs/ledger.csv，按任务类别/宏/阶段/周期输出成功率、耗时与 token 统计基线。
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

function Get-LedgerTaskCategory([Parameter(Mandatory)][AllowEmptyString()][string]$Slug) {
    switch -Regex ($Slug.ToLowerInvariant()) {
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

function Get-LedgerMacroSubcategory([Parameter(Mandatory)][AllowEmptyString()][string]$Slug) {
    switch -Regex ($Slug.ToLowerInvariant()) {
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
    param([AllowNull()][AllowEmptyString()][string]$Result = '', [AllowNull()][AllowEmptyString()][string]$FailReason = '',
          [AllowNull()][AllowEmptyString()][string]$Slug = '', [AllowNull()][AllowEmptyString()][string]$Note = '')
    $res = if ($null -eq $Result) { '' } else { $Result.Trim().ToLowerInvariant() }
    if ($res -in @('success','pass','paused')) { return '' }
    $r = if ($null -eq $FailReason) { '' } else { $FailReason.Trim().ToLowerInvariant() }
    $s = if ($null -eq $Slug) { '' } else { $Slug.Trim() }
    $n = if ($null -eq $Note) { '' } else { $Note.Trim() }
    if ($r -in @('safety-denied','confirm-timeout','stale-context')) { return 'policy_refusal' }
    if ($r -ceq 'perm-missing' -and ($s -match '(?i)(?:^|[-_])(neg|unauth|revoked|deny|stage6b3a)(?:[-_]|$)' -or $n -match '(?i)\bneg\b|expected-refusal')) { return 'policy_refusal' }
    if ($res -ceq 'timeout' -or $r -in @('dispatch-timeout','in-flight-tool-interrupted','mcp-transport-failure') -or $n -match '(?i)in-flight-tool-interrupted|mcp-transport-failure') { return 'unknown_interrupted' }
    return 'runtime_failure'
}

function Get-LedgerStageTag([Parameter(Mandatory)][AllowEmptyString()][string]$Slug) {
    if ($Slug.ToLowerInvariant() -match '^(stage\d+(?:[a-z]\d*)*)(?:[-_]|$)') { return $Matches[1] }
    return ''
}

function Get-LedgerPeriodKey {
    param([AllowNull()][AllowEmptyString()][string]$RawTime, [Parameter(Mandatory)][ValidateSet('daily','weekly')][string]$Period)
    if ([string]::IsNullOrWhiteSpace($RawTime)) { return 'unknown' }
    $dt = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($RawTime.Trim(), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AllowWhiteSpaces, [ref]$dt)) { return 'unknown' }
    if ($Period -ceq 'daily') { return $dt.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
    return ("{0:D4}-W{1:D2}" -f [Globalization.ISOWeek]::GetYear($dt.DateTime), [Globalization.ISOWeek]::GetWeekOfYear($dt.DateTime))
}

function Try-ParseLedgerNumber([AllowNull()][AllowEmptyString()][string]$Raw) {
    if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
    $v = 0.0
    if ([double]::TryParse($Raw.Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return $null
}

function Get-LedgerMedian([double[]]$Values) {
    if ($null -eq $Values -or $Values.Count -eq 0) { return $null }
    $s = @($Values | Sort-Object); $m = [int][Math]::Floor($s.Count / 2)
    if (($s.Count % 2) -eq 1) { return [Math]::Round($s[$m], 2) }
    return [Math]::Round((($s[$m - 1] + $s[$m]) / 2.0), 2)
}

function Get-LedgerGroupStats {
    param([Parameter(Mandatory)][string]$Name, [AllowEmptyCollection()][object[]]$Rows)
    $list = @($Rows); $total = $list.Count
    $ok = @($list | Where-Object { $_.result -ceq 'success' -or $_.result -ceq 'pass' }).Count
    $fail = @($list | Where-Object { $_.result -ceq 'fail' }).Count
    $paused = @($list | Where-Object { $_.result -ceq 'paused' }).Count
    $to = @($list | Where-Object { $_.result -ceq 'timeout' }).Count
    $pf = @($list | Where-Object { $_.result -ceq 'preflight-fail' }).Count
    $durs = [Collections.Generic.List[double]]::new(); $inL = [Collections.Generic.List[double]]::new()
    $outL = [Collections.Generic.List[double]]::new(); $uncL = [Collections.Generic.List[double]]::new(); $crL = [Collections.Generic.List[double]]::new()
    [double]$inSum = 0; [double]$outSum = 0; [double]$crSum = 0; [double]$uncSum = 0
    $polRef = 0; $rtFail = 0; $unkInt = 0
    $gp = { param($o,$k) $p = $o.PSObject.Properties[$k]; if ($null -ne $p -and $null -ne $p.Value) { [string]$p.Value } else { '' } }

    foreach ($row in $list) {
        switch (Get-LedgerFailureBucket -Result (& $gp $row 'result') -FailReason (& $gp $row 'fail_reason') -Slug (& $gp $row 'slug') -Note (& $gp $row 'note')) {
            'policy_refusal' { $polRef++ }; 'runtime_failure' { $rtFail++ }; 'unknown_interrupted' { $unkInt++ }
        }
        $d = Try-ParseLedgerNumber $row.dur_s; if ($null -ne $d) { $durs.Add($d) }
        $iv = Try-ParseLedgerNumber $row.in_tok
        if ($null -ne $iv) {
            $inL.Add($iv); $inSum += $iv
            $cr = Try-ParseLedgerNumber $row.cache_read; $crv = if ($null -ne $cr -and $cr -ge 0) { $cr } else { 0.0 }
            $crSum += $crv; $uv = [Math]::Max(0.0, $iv - $crv); $uncL.Add($uv); $uncSum += $uv
            if ($null -ne $cr -and $iv -gt 0) { $crL.Add($cr / $iv) }
        }
        $ov = Try-ParseLedgerNumber $row.out_tok; if ($null -ne $ov) { $outL.Add($ov); $outSum += $ov }
    }
    $opDen = $total - $polRef
    $avgInt = { param($l) if ($l.Count -gt 0) { [int64][Math]::Round((($l | Measure-Object -Average).Average), 0) } else { $null } }
    return [pscustomobject]@{
        category=$Name; runs=$total; success=$ok; fail=$fail; paused=$paused; timeout=$to; preflight_fail=$pf
        other=($total - $ok - $fail - $paused - $to - $pf); policy_refusal=$polRef; runtime_failure=$rtFail; unknown_interrupted=$unkInt
        success_rate_pct=$(if ($total -gt 0) { [Math]::Round(($ok * 100.0) / $total, 1) } else { 0.0 })
        operational_success_rate_pct=$(if ($opDen -gt 0) { [Math]::Round(($ok * 100.0) / $opDen, 1) } else { 0.0 })
        avg_dur_s=$(if ($durs.Count -gt 0) { [Math]::Round((($durs | Measure-Object -Average).Average), 1) } else { $null })
        median_dur_s=(Get-LedgerMedian $durs.ToArray())
        total_in_tok=$(if ($inL.Count -gt 0) { [int64][Math]::Round($inSum, 0) } else { [int64]0 })
        total_out_tok=$(if ($outL.Count -gt 0) { [int64][Math]::Round($outSum, 0) } else { [int64]0 })
        total_cache_read=$(if ($inL.Count -gt 0) { [int64][Math]::Round($crSum, 0) } else { [int64]0 })
        total_uncached_in_tok=$(if ($uncL.Count -gt 0) { [int64][Math]::Round($uncSum, 0) } else { [int64]0 })
        avg_in_tok=(& $avgInt $inL); avg_uncached_in_tok=(& $avgInt $uncL); avg_out_tok=(& $avgInt $outL)
        avg_cache_hit_pct=$(if ($crL.Count -gt 0) { [Math]::Round((($crL | Measure-Object -Average).Average) * 100.0, 1) } else { $null })
    }
}

function Get-LedgerReportData {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [string]$SinceDate = '', [ValidateRange(0, 3650)][int]$RecentDays = 0,
          [string]$BrainFilter = 'codex', [ValidateSet('', 'daily', 'weekly')][string]$Period = '', [Nullable[DateTime]]$ReferenceDate = $null)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "找不到台账文件：$Path" }
    if ($RecentDays -gt 0 -and -not [string]::IsNullOrWhiteSpace($SinceDate)) { throw '不能同时指定 -Since 与 -RecentDays，请二选一。' }
    if (-not [string]::IsNullOrWhiteSpace($SinceDate) -and $SinceDate -notmatch '^\d{4}-\d{2}-\d{2}$') { throw "Since 日期格式须为 YYYY-MM-DD：$SinceDate" }
    $ref = if ($null -ne $ReferenceDate) { [DateTime]$ReferenceDate } else { [DateTime]::Now }
    $effSince = if ($RecentDays -gt 0) { $ref.Date.AddDays(-($RecentDays - 1)).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } else { $SinceDate }

    $raw = @(Import-Csv -LiteralPath $Path -Encoding utf8)
    $filtered = @($raw | Where-Object {
        ($BrainFilter -ceq 'all' -or ([string]$_.brain) -ceq $BrainFilter) -and
        ([string]::IsNullOrWhiteSpace($effSince) -or (([string]$_.time) -match '^\d{4}-\d{2}-\d{2}' -and ([string]$_.time).Substring(0, 10) -ge $effSince))
    })
    $addTo = { param($map,$k,$v) if (-not $map.ContainsKey($k)) { $map[$k] = [Collections.Generic.List[object]]::new() }; $map[$k].Add($v) }
    $gCat = @{}; $gMac = @{}; $gStg = @{}; $gPer = @{}
    foreach ($r in $filtered) {
        $sl = [string]$r.slug; $cat = Get-LedgerTaskCategory $sl
        & $addTo $gCat $cat $r
        if ($cat -ceq 'macro') { & $addTo $gMac (Get-LedgerMacroSubcategory $sl) $r }
        $st = Get-LedgerStageTag $sl; if ($st) { & $addTo $gStg $st $r }
        if ($Period) { & $addTo $gPer (Get-LedgerPeriodKey -RawTime ([string]$r.time) -Period $Period) $r }
    }
    $build = { param($map,$keys) @($keys | Where-Object { $map.ContainsKey($_) -and $map[$_].Count -gt 0 } | ForEach-Object { Get-LedgerGroupStats -Name $_ -Rows $map[$_].ToArray() }) }
    $perKeys = @($gPer.Keys | Sort-Object -Property @{ Expression = { if ($_ -ceq 'unknown') { 1 } else { 0 } } }, @{ Expression = { $_ } })
    $failReasons = @($filtered | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.fail_reason) } | Group-Object fail_reason |
        Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Name'; Ascending = $true } |
        ForEach-Object { [pscustomobject]@{ fail_reason = $_.Name; count = $_.Count } })

    return [pscustomobject]@{
        since=$effSince; recent_days=$RecentDays; brain=$BrainFilter; total_rows=$raw.Count; matched_rows=$filtered.Count
        overall=(Get-LedgerGroupStats -Name 'overall' -Rows $filtered)
        categories=@(& $build $gCat @('xhs','taobao_jd','bluetooth','wechat','p0','bili','macro','stage6','other'))
        macro_breakdown=@(& $build $gMac @('macro:xhs','macro:taobao','macro:wechat','macro:jd','macro:bili','macro:system','macro:social','macro:batch','macro:other'))
        stage_breakdown=@(& $build $gStg @($gStg.Keys | Sort-Object))
        period_breakdown=@(& $build $gPer $perKeys)
        fail_reasons=@($failReasons)
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $target = if ($LedgerPath) { $LedgerPath } else { Join-Path (Split-Path $PSScriptRoot -Parent) 'docs\runs\ledger.csv' }
    $rep = Get-LedgerReportData -Path $target -SinceDate $Since -RecentDays $RecentDays -BrainFilter $Brain -Period $ByPeriod
    if ($Json) { $rep | ConvertTo-Json -Depth 6; exit 0 }
    $cols = @('category','runs','success','fail','paused','timeout','preflight_fail','success_rate_pct','operational_success_rate_pct','avg_dur_s','median_dur_s','avg_in_tok','avg_uncached_in_tok','avg_cache_hit_pct','avg_out_tok')
    Write-Host ("Ledger 统计（brain={0}, since={1}, matched={2}/{3}）" -f $rep.brain, $(if ($rep.since) { $rep.since } else { 'all' }), $rep.matched_rows, $rep.total_rows) -ForegroundColor Cyan
    (@($rep.categories) + @($rep.overall)) | Format-Table -Property $cols -AutoSize
    if ($ByMacro -and $rep.macro_breakdown.Count -gt 0) { Write-Host '宏细分统计：' -ForegroundColor Cyan; $rep.macro_breakdown | Format-Table -Property $cols -AutoSize }
    if ($ByStage -and $rep.stage_breakdown.Count -gt 0) { Write-Host '阶段细分统计：' -ForegroundColor Cyan; $rep.stage_breakdown | Format-Table -Property $cols -AutoSize }
    if ($ByPeriod -and $rep.period_breakdown.Count -gt 0) {
        Write-Host ("周期趋势统计（{0}）：" -f $ByPeriod) -ForegroundColor Cyan
        $rep.period_breakdown | Select-Object category, runs, success, fail, paused, timeout, preflight_fail, success_rate_pct, total_in_tok, avg_in_tok, avg_cache_hit_pct, avg_dur_s, median_dur_s | Format-Table -AutoSize
    }
    if ($rep.fail_reasons.Count -gt 0) { Write-Host '失败原因分布：' -ForegroundColor DarkGray; $rep.fail_reasons | Format-Table fail_reason, count -AutoSize }
}
