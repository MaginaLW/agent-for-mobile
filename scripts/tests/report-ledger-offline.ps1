#Requires -Version 7.5
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$scriptPath = Join-Path $repoRoot 'scripts\report-ledger.ps1'
$pwshPath = (Get-Process -Id $PID).Path
. $scriptPath

$passed = 0
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Test-Case([string]$Name, [scriptblock]$Body) {
    & $Body
    $script:passed++
}

$scratch = Join-Path $repoRoot ('.checks\report-ledger-offline-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $scratch -Force | Out-Null

try {
    $csvPath = Join-Path $scratch 'ledger.csv'
    @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-11-17T10:00:00,m1-xhs-old,1,codex,,1,10000,100,5000,0,,20,success,,,,
2026-11-18T10:00:00,m1-xhs-new,1,codex,,1,20000,200,15000,0,,40,success,,,,
2026-11-18T11:00:00,m1-xhs-fail,1,codex,,1,10000,100,0,0,,30,fail,,,,verify-fail
2026-11-19T09:00:00,m1-taobao-order,1,codex,,1,,,,,,180,timeout,,,,dispatch-timeout
2026-11-19T10:00:00,skill-macro-xhs,1,codex,,1,0,50,0,0,,12,success,,,,
2026-11-19T11:00:00,legacy-claude,1,claude,sonnet,5,1000,100,0,0,0.2,10,success,,,,
"@ | Set-Content -LiteralPath $csvPath -Encoding utf8

    Test-Case 'filters_by_since_and_brain_and_handles_zero_and_empty_metrics' {
        $data = Get-LedgerReportData -Path $csvPath -SinceDate '2026-11-18' -BrainFilter 'codex'
        Assert-True ($data.total_rows -eq 6) "预期总行数 6，实际 $($data.total_rows)"
        Assert-True ($data.matched_rows -eq 4) "预期命中 4，实际 $($data.matched_rows)"
        Assert-True ($data.overall.success -eq 2) 'success 计数不符'
        Assert-True ($data.overall.fail -eq 1) 'fail 计数不符'
        Assert-True ($data.overall.timeout -eq 1) 'timeout 计数不符'
        Assert-True ($data.overall.success_rate_pct -eq 50.0) '总体成功率应为 50.0'

        $xhs = @($data.categories | Where-Object { $_.category -ceq 'xhs' })[0]
        Assert-True ($xhs.runs -eq 2) 'xhs 应有 2 条'
        Assert-True ($xhs.avg_dur_s -eq 35.0) 'xhs 平均耗时应为 35.0'
        Assert-True ($xhs.avg_in_tok -eq 15000) 'xhs 平均输入 token 应为 15000'
        Assert-True ($xhs.avg_cache_hit_pct -eq 37.5) 'xhs 平均缓存命中率应为 37.5'

        $macro = @($data.categories | Where-Object { $_.category -ceq 'macro' })[0]
        Assert-True ($macro.runs -eq 1 -and $null -eq $macro.avg_cache_hit_pct) 'in_tok=0 时缓存命中率应安全为 null'
    }

    Test-Case 'categorizes_m3_macro_runs_under_macro' {
        Assert-True ((Get-LedgerTaskCategory 'm3-taobao-readonly-prep-20261125') -ceq 'macro') 'm3-taobao-readonly-prep-20261125 应归类为 macro'
        Assert-True ((Get-LedgerTaskCategory 'm3-wechat-readonly-prep-20261125') -ceq 'macro') 'm3-wechat-readonly-prep-20261125 应归类为 macro'
        Assert-True ((Get-LedgerTaskCategory 'bili-readonly-browse') -ceq 'bili') 'bili-readonly-browse 应归类为 bili'

        $m3CsvPath = Join-Path $scratch 'ledger-m3.csv'
        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-11-25T10:00:00,m3-taobao-readonly-prep-20261125,1,codex,,1,1000,50,500,0,,10,success,,,,
2026-11-25T10:05:00,m3-wechat-readonly-prep-20261125,1,codex,,1,1200,60,600,0,,12,success,,,,
2026-11-25T10:10:00,m3-jd-readonly-prep-20261125,1,codex,,1,1400,70,700,0,,15,paused,,,,
2026-11-25T10:15:00,m3-bili-readonly-promote-20261125,1,codex,,1,1600,80,800,0,,18,paused,,,,
2026-11-25T10:20:00,m3-bili-readonly-promote-r2-20261125,1,codex,,1,1800,90,900,0,,20,success,,,,
2026-11-25T10:25:00,skill-macro-xhs-tokyo-20261125,1,codex,,1,2000,100,1000,0,,25,fail,,,,verify-fail
"@ | Set-Content -LiteralPath $m3CsvPath -Encoding utf8
        $m3Data = Get-LedgerReportData -Path $m3CsvPath -SinceDate '2026-11-25' -BrainFilter 'codex'
        $m3Macro = @($m3Data.categories | Where-Object { $_.category -ceq 'macro' })[0]
        Assert-True ($null -ne $m3Macro -and $m3Macro.runs -eq 6 -and $m3Macro.success -eq 3 -and $m3Macro.paused -eq 2 -and $m3Macro.fail -eq 1) 'm3-* 宏任务应聚合到 macro 类别并统计 paused'

        $bySub = @{}
        foreach ($item in $m3Data.macro_breakdown) { $bySub[$item.category] = $item }
        Assert-True ($bySub['macro:taobao'].runs -eq 1 -and $bySub['macro:wechat'].runs -eq 1) 'macro_breakdown 缺少 taobao/wechat'
        Assert-True ($bySub['macro:jd'].paused -eq 1 -and $bySub['macro:bili'].runs -eq 2 -and $bySub['macro:bili'].paused -eq 1 -and $bySub['macro:bili'].success -eq 1) 'macro_breakdown jd/bili 统计不符'
        Assert-True ($bySub['macro:xhs'].fail -eq 1) 'macro_breakdown xhs 统计不符'

        $tableOut = (& $pwshPath -NoProfile -File $scriptPath -LedgerPath $m3CsvPath -Since '2026-11-25' -ByMacro) -join "`n"
        if ($LASTEXITCODE -ne 0) { throw "report-ledger.ps1 -ByMacro 执行失败，exit=$LASTEXITCODE" }
        Assert-True ($tableOut -match '\bpaused\b') '默认报表输出应包含 paused 列'
        Assert-True ($tableOut.Contains('macro:bili', [StringComparison]::Ordinal)) '-ByMacro 应输出 macro:bili 细分行'
    }

    Test-Case 'categorizes_stage6_and_macro_system_runs' {
        Assert-True ((Get-LedgerTaskCategory 'stage6b1-intent-away-rebuild-20261127') -ceq 'stage6') 'stage6* 应归类为 stage6'
        Assert-True ((Get-LedgerTaskCategory 'stage6a-console-readonly-20261127') -ceq 'stage6') 'stage6a* 应归类为 stage6'
        foreach ($sysApp in @('settings', 'calculator', 'clock', 'calendar', 'filemanager', 'notes', 'gallery')) {
            $slug = "m3-$sysApp-readonly-20261127"
            Assert-True ((Get-LedgerTaskCategory $slug) -ceq 'macro') "$slug 应归类为 macro"
            Assert-True ((Get-LedgerMacroSubcategory $slug) -ceq 'macro:system') "$slug 应归类为 macro:system"
        }

        $sysCsvPath = Join-Path $scratch 'ledger-stage6-sys.csv'
        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-11-27T00:38:17,m3-settings-state-20261127,1,codex,,1,1000,50,500,0,,22,success,,,,
2026-11-27T00:41:47,m3-notes-readonly-20261127,1,codex,,1,1200,60,600,0,,19,fail,,,,safety-denied
2026-11-27T00:45:00,m3-unknown-app-20261127,1,codex,,1,900,40,300,0,,15,success,,,,
2026-11-27T07:46:21,stage6a-console-readonly-20261127,1,codex,,1,2000,100,1000,0,,63,success,,,,
2026-11-27T22:57:17,stage6b1-lockscreen-notify-deny-r4-20261127,1,codex,,1,,,,,,480,timeout,,,,dispatch-timeout
2026-11-27T23:10:00,misc-unclassified-run,1,codex,,1,500,20,100,0,,10,success,,,,
"@ | Set-Content -LiteralPath $sysCsvPath -Encoding utf8
        $sysData = Get-LedgerReportData -Path $sysCsvPath -SinceDate '2026-11-27' -BrainFilter 'codex'
        $catNames = @($sysData.categories | ForEach-Object { $_.category })
        $stage6Idx = [Array]::IndexOf($catNames, 'stage6')
        $otherIdx = [Array]::IndexOf($catNames, 'other')
        Assert-True ($stage6Idx -ge 0 -and $otherIdx -gt $stage6Idx) 'categories 中 stage6 应位于 other 之前'
        $stage6Cat = @($sysData.categories | Where-Object { $_.category -ceq 'stage6' })[0]
        Assert-True ($stage6Cat.runs -eq 2 -and $stage6Cat.success -eq 1 -and $stage6Cat.timeout -eq 1) 'stage6 聚合统计不符'

        $macroNames = @($sysData.macro_breakdown | ForEach-Object { $_.category })
        $macroSysIdx = [Array]::IndexOf($macroNames, 'macro:system')
        $macroOtherIdx = [Array]::IndexOf($macroNames, 'macro:other')
        Assert-True ($macroSysIdx -ge 0 -and $macroOtherIdx -gt $macroSysIdx) 'macro_breakdown 中 macro:system 应位于 macro:other 之前'
        $macroSys = @($sysData.macro_breakdown | Where-Object { $_.category -ceq 'macro:system' })[0]
        Assert-True ($macroSys.runs -eq 2 -and $macroSys.success -eq 1 -and $macroSys.fail -eq 1) 'macro:system 聚合统计不符'
    }

    Test-Case 'categorizes_extended_macro_system_and_macro_social_excluding_kuaishou' {
        foreach ($extSys in @('weather', 'recorder', 'browser', 'music', 'notifications', 'notif')) {
            $slug = "m3-$extSys-readonly-20261129"
            Assert-True ((Get-LedgerTaskCategory $slug) -ceq 'macro') "$slug 应归类为 macro"
            Assert-True ((Get-LedgerMacroSubcategory $slug) -ceq 'macro:system') "$slug 应归类为 macro:system"
        }
        foreach ($socialApp in @('douyin', 'zhihu', 'weibo')) {
            $slug = "m3-$socialApp-readonly-20261129"
            Assert-True ((Get-LedgerTaskCategory $slug) -ceq 'macro') "$slug 应归类为 macro"
            Assert-True ((Get-LedgerMacroSubcategory $slug) -ceq 'macro:social') "$slug 应归类为 macro:social"
        }
        Assert-True ((Get-LedgerMacroSubcategory 'm3-kuaishou-readonly-20261129') -ceq 'macro:other') 'kuaishou 严禁归入 macro:social'

        $extCsvPath = Join-Path $scratch 'ledger-stage6b3b.csv'
        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-11-29T09:00:00,m3-weather-readonly-20261129,1,codex,,1,1000,50,500,0,,18,success,,,,
2026-11-29T09:01:00,m3-recorder-readonly-20261129,1,codex,,1,1000,50,500,0,,19,success,,,,
2026-11-29T09:02:00,m3-browser-readonly-20261129,1,codex,,1,1000,50,500,0,,20,success,,,,
2026-11-29T09:03:00,m3-music-readonly-20261129,1,codex,,1,1000,50,500,0,,21,success,,,,
2026-11-29T09:04:00,m3-notifications-readonly-digest-20261129,1,codex,,1,1000,50,500,0,,16,fail,,,,perm-missing
2026-11-29T09:05:00,m3-douyin-readonly-20261129,1,codex,,1,1500,80,700,0,,25,success,,,,
2026-11-29T09:06:00,m3-zhihu-readonly-20261129,1,codex,,1,1400,70,600,0,,24,success,,,,
2026-11-29T09:07:00,m3-weibo-readonly-20261129,1,codex,,1,1300,60,500,0,,22,paused,,,,
2026-11-29T09:08:00,m3-kuaishou-excluded-20261129,1,codex,,1,900,40,300,0,,15,fail,,,,safety-denied
"@ | Set-Content -LiteralPath $extCsvPath -Encoding utf8
        $extData = Get-LedgerReportData -Path $extCsvPath -SinceDate '2026-11-29' -BrainFilter 'codex'
        $macroNames = @($extData.macro_breakdown | ForEach-Object { $_.category })
        $sysIdx = [Array]::IndexOf($macroNames, 'macro:system')
        $socialIdx = [Array]::IndexOf($macroNames, 'macro:social')
        $otherIdx = [Array]::IndexOf($macroNames, 'macro:other')
        Assert-True ($sysIdx -ge 0 -and $socialIdx -gt $sysIdx -and $otherIdx -gt $socialIdx) 'macro_breakdown 排序应为 macro:system -> macro:social -> macro:other'

        $bySub = @{}
        foreach ($item in $extData.macro_breakdown) { $bySub[$item.category] = $item }
        Assert-True ($bySub['macro:system'].runs -eq 5 -and $bySub['macro:system'].success -eq 4 -and $bySub['macro:system'].fail -eq 1) '扩展 macro:system 统计不符'
        Assert-True ($bySub['macro:social'].runs -eq 3 -and $bySub['macro:social'].success -eq 2 -and $bySub['macro:social'].paused -eq 1) 'macro:social 统计不符'
        Assert-True ($bySub['macro:other'].runs -eq 1) 'kuaishou 应留在 macro:other（1 条）'

        $tableOut = (& $pwshPath -NoProfile -File $scriptPath -LedgerPath $extCsvPath -Since '2026-11-29' -ByMacro) -join "`n"
        if ($LASTEXITCODE -ne 0) { throw "report-ledger.ps1 -ByMacro 执行失败，exit=$LASTEXITCODE" }
        Assert-True ($tableOut.Contains('macro:social', [StringComparison]::Ordinal)) '-ByMacro 应输出 macro:social 细分行'
    }

    Test-Case 'rejects_invalid_since_format' {
        $err = $null
        try { Get-LedgerReportData -Path $csvPath -SinceDate '2026/11/18' | Out-Null } catch { $err = $_ }
        Assert-True ($null -ne $err -and $err.Exception.Message -match 'YYYY-MM-DD') '非法日期未被拒绝'
    }

    Test-Case 'json_cli_roundtrips_real_ledger' {
        $jsonOut = & $pwshPath -NoProfile -File $scriptPath -Since '2026-11-18' -Json
        if ($LASTEXITCODE -ne 0) { throw "report-ledger.ps1 执行失败，exit=$LASTEXITCODE" }
        $parsed = ($jsonOut -join "`n") | ConvertFrom-Json -Depth 8
        Assert-True ($parsed.matched_rows -ge 1) '真实 ledger.csv 2026-11-18 以来应至少有一条记录'
        Assert-True ($null -ne $parsed.overall) 'JSON 缺少 overall 节点'

        $byMacroOut = & $pwshPath -NoProfile -File $scriptPath -Since '2026-11-26' -ByMacro -Json
        if ($LASTEXITCODE -ne 0) { throw "report-ledger.ps1 -Since '2026-11-26' -ByMacro -Json 执行失败，exit=$LASTEXITCODE" }
        $byMacroParsed = ($byMacroOut -join "`n") | ConvertFrom-Json -Depth 8
        Assert-True ($null -ne $byMacroParsed.overall) '2026-11-26 JSON 缺少 overall 节点'
        Assert-True ($null -ne $byMacroParsed.overall.PSObject.Properties['paused']) '2026-11-26 overall 缺少 paused 属性'
        $bySub = @{}
        foreach ($item in $byMacroParsed.macro_breakdown) { $bySub[$item.category] = $item }
        Assert-True ($bySub.ContainsKey('macro:taobao') -and $bySub['macro:taobao'].success -ge 1) '真实 ledger.csv 2026-11-26 macro_breakdown 缺少 macro:taobao 或 success < 1'
        Assert-True ($bySub.ContainsKey('macro:bili') -and $bySub['macro:bili'].success -ge 1) '真实 ledger.csv 2026-11-26 macro_breakdown 缺少 macro:bili 或 success < 1'

        $since27Out = & $pwshPath -NoProfile -File $scriptPath -Since '2026-11-27' -ByMacro -Json
        if ($LASTEXITCODE -ne 0) { throw "report-ledger.ps1 -Since '2026-11-27' -ByMacro -Json 执行失败，exit=$LASTEXITCODE" }
        $since27Parsed = ($since27Out -join "`n") | ConvertFrom-Json -Depth 8
        $byCat27 = @{}
        foreach ($item in $since27Parsed.categories) { $byCat27[$item.category] = $item }
        Assert-True ($byCat27.ContainsKey('stage6') -and $byCat27['stage6'].runs -ge 1) '真实 ledger.csv 2026-11-27 categories 缺少 stage6'
        $bySub27 = @{}
        foreach ($item in $since27Parsed.macro_breakdown) { $bySub27[$item.category] = $item }
        Assert-True ($bySub27.ContainsKey('macro:system') -and $bySub27['macro:system'].runs -ge 1 -and $bySub27['macro:system'].success -ge 1) '真实 ledger.csv 2026-11-27 macro_breakdown 缺少 macro:system'
    }

    Test-Case 'daily_period_aggregation_accuracy' {
        $dailyCsvPath = Join-Path $scratch 'ledger-daily.csv'
        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-11-28T10:00:00,m3-weather-readonly,1,codex,,1,10000,100,5000,0,,20,success,,,,
2026-11-28T11:00:00,m3-douyin-readonly,1,codex,,1,20000,250,15000,0,,40,paused,,,,
2026-11-28T12:00:00,m3-xhs-readonly,1,codex,,1,30000,150,0,0,,30,fail,,,,verify-fail
2026-11-29T09:00:00,m3-music-readonly,1,codex,,1,,,,,,15,timeout,,,,dispatch-timeout
"@ | Set-Content -LiteralPath $dailyCsvPath -Encoding utf8

        $dailyData = Get-LedgerReportData -Path $dailyCsvPath -SinceDate '2026-11-28' -BrainFilter 'codex' -Period 'daily'
        $keys = @($dailyData.period_breakdown | ForEach-Object { $_.category })
        Assert-True (($keys -join ',') -ceq '2026-11-28,2026-11-29') "daily keys 排序不符：$($keys -join ',')"

        $d28 = $dailyData.period_breakdown[0]
        Assert-True ($d28.runs -eq 3 -and $d28.success -eq 1 -and $d28.fail -eq 1 -and $d28.paused -eq 1) '2026-11-28 计数统计不符'
        Assert-True ($d28.total_in_tok -is [int64] -and $d28.total_in_tok -eq 60000) "2026-11-28 total_in_tok 应为 60000，实际 $($d28.total_in_tok)"
        Assert-True ($d28.total_out_tok -is [int64] -and $d28.total_out_tok -eq 500) "2026-11-28 total_out_tok 应为 500，实际 $($d28.total_out_tok)"
        Assert-True ($d28.avg_in_tok -eq 20000) "2026-11-28 avg_in_tok 应为 20000，实际 $($d28.avg_in_tok)"
        Assert-True ($d28.avg_cache_hit_pct -eq 41.7) "2026-11-28 avg_cache_hit_pct 应为 41.7，实际 $($d28.avg_cache_hit_pct)"
        Assert-True ($d28.median_dur_s -eq 30.0) "2026-11-28 median_dur_s 应为 30，实际 $($d28.median_dur_s)"

        $d29 = $dailyData.period_breakdown[1]
        Assert-True ($d29.runs -eq 1 -and $d29.timeout -eq 1) '2026-11-29 计数统计不符'
        Assert-True ($d29.total_in_tok -is [int64] -and $d29.total_in_tok -eq 0) '空 in_tok 时 total_in_tok 应为 [int64]0'
        Assert-True ($d29.total_out_tok -is [int64] -and $d29.total_out_tok -eq 0) '空 out_tok 时 total_out_tok 应为 [int64]0'

        $dailyOut = (& $pwshPath -NoProfile -File $scriptPath -LedgerPath $dailyCsvPath -Since '2026-11-28' -ByPeriod daily) -join "`n"
        if ($LASTEXITCODE -ne 0) { throw "report-ledger.ps1 -ByPeriod daily 执行失败，exit=$LASTEXITCODE" }
        Assert-True ($dailyOut.Contains('周期趋势统计（daily）：', [StringComparison]::Ordinal)) '-ByPeriod daily 缺少周期趋势标题'
        Assert-True ($dailyOut.Contains('total_in_tok', [StringComparison]::Ordinal)) '-ByPeriod daily 缺少 total_in_tok 列'
        Assert-True ($dailyOut.Contains('2026-11-28', [StringComparison]::Ordinal) -and $dailyOut.Contains('2026-11-29', [StringComparison]::Ordinal)) '-ByPeriod daily 缺少日期行'
    }

    Test-Case 'weekly_period_iso_month_boundary' {
        Assert-True ((Get-LedgerPeriodKey -RawTime '2026-11-29T23:59:59' -Period 'weekly') -ceq '2026-W48') '2026-11-29 应属于 2026-W48'
        Assert-True ((Get-LedgerPeriodKey -RawTime '2026-11-30T00:00:00' -Period 'weekly') -ceq '2026-W49') '2026-11-30 应属于 2026-W49'
        Assert-True ((Get-LedgerPeriodKey -RawTime '2026-11-29T10:00:00+08:00' -Period 'daily') -ceq '2026-11-29') '带偏移量时间戳 daily 应提取 2026-11-29'

        $weeklyCsvPath = Join-Path $scratch 'ledger-weekly.csv'
        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-12-01T08:00:00,m3-bili-readonly,1,codex,,1,3000,150,1500,0,,30,success,,,,
2026-11-29T23:59:59,m3-weather-readonly,1,codex,,1,1000,50,500,0,,10,success,,,,
2026-11-30T00:00:00,m3-calendar-readonly,1,codex,,1,2000,100,1000,0,,20,paused,,,,
"@ | Set-Content -LiteralPath $weeklyCsvPath -Encoding utf8

        $weeklyData = Get-LedgerReportData -Path $weeklyCsvPath -SinceDate '2026-11-29' -BrainFilter 'codex' -Period 'weekly'
        $wKeys = @($weeklyData.period_breakdown | ForEach-Object { $_.category })
        Assert-True (($wKeys -join ',') -ceq '2026-W48,2026-W49') "weekly keys 排序不符：$($wKeys -join ',')"
        Assert-True ($weeklyData.period_breakdown[0].runs -eq 1 -and $weeklyData.period_breakdown[0].total_in_tok -eq 1000) '2026-W48 统计不符'
        Assert-True ($weeklyData.period_breakdown[1].runs -eq 2 -and $weeklyData.period_breakdown[1].success -eq 1 -and $weeklyData.period_breakdown[1].paused -eq 1 -and $weeklyData.period_breakdown[1].total_in_tok -eq 5000) '2026-W49 统计不符'
    }

    Test-Case 'rejects_invalid_by_period_and_buckets_unparseable_time_as_unknown' {
        $badCliOut = & $pwshPath -NoProfile -File $scriptPath -LedgerPath $csvPath -ByPeriod monthly 2>&1
        Assert-True ($LASTEXITCODE -ne 0) '非法 -ByPeriod monthly 应被 CLI 拒绝并非零退出'
        Assert-True (($badCliOut -join "`n") -match 'ValidateSet|monthly') '非法 -ByPeriod 错误信息未反映参数校验失败'

        $periodErr = $null
        try { Get-LedgerReportData -Path $csvPath -Period 'monthly' | Out-Null } catch { $periodErr = $_ }
        Assert-True ($null -ne $periodErr) 'Get-LedgerReportData 应拒绝非法 -Period'

        Assert-True ((Get-LedgerPeriodKey -RawTime 'not-a-timestamp' -Period 'daily') -ceq 'unknown') '非法时间戳应返回 unknown'
        Assert-True ((Get-LedgerPeriodKey -RawTime $null -Period 'weekly') -ceq 'unknown') '空时间戳应返回 unknown'

        $badTimeCsvPath = Join-Path $scratch 'ledger-badtime.csv'
        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
not-a-timestamp,m3-bad-time,1,codex,,1,1000,50,500,0,,10,success,,,,
,m3-empty-time,1,codex,,1,2000,100,1000,0,,20,fail,,,,verify-fail
2026-11-30T10:00:00,m3-valid-time,1,codex,,1,3000,150,1500,0,,30,success,,,,
"@ | Set-Content -LiteralPath $badTimeCsvPath -Encoding utf8

        $badData = Get-LedgerReportData -Path $badTimeCsvPath -BrainFilter 'codex' -Period 'daily'
        $bKeys = @($badData.period_breakdown | ForEach-Object { $_.category })
        Assert-True (($bKeys -join ',') -ceq '2026-11-30,unknown') "unknown 应排在末尾，实际：$($bKeys -join ',')"
        Assert-True ($badData.period_breakdown[1].runs -eq 2 -and $badData.period_breakdown[1].total_in_tok -eq 3000 -and $badData.period_breakdown[1].total_out_tok -eq 150) 'unknown 分桶统计不符'
    }

    Test-Case 'period_cli_and_json_against_real_ledger' {
        $dailyJsonOut = & $pwshPath -NoProfile -File $scriptPath -ByPeriod daily -Since '2026-11-24' -Json
        if ($LASTEXITCODE -ne 0) { throw "report-ledger.ps1 -ByPeriod daily -Since '2026-11-24' -Json 执行失败，exit=$LASTEXITCODE" }
        $dailyParsed = ($dailyJsonOut -join "`n") | ConvertFrom-Json -Depth 8
        Assert-True ($null -ne $dailyParsed.period_breakdown -and $dailyParsed.period_breakdown.Count -ge 1) '真实 ledger.csv -ByPeriod daily 缺少 period_breakdown'
        $byDay = @{}
        foreach ($item in $dailyParsed.period_breakdown) { $byDay[$item.category] = $item }
        Assert-True ($byDay.ContainsKey('2026-11-29') -and $byDay['2026-11-29'].runs -ge 1 -and $byDay['2026-11-29'].total_in_tok -gt 0) '真实 ledger.csv -ByPeriod daily 缺少 2026-11-29 统计'
        Assert-True ($null -ne $dailyParsed.overall.PSObject.Properties['total_in_tok'] -and $null -ne $dailyParsed.overall.PSObject.Properties['total_out_tok']) 'overall 缺少 total_in_tok/total_out_tok'

        $weeklyTableOut = (& $pwshPath -NoProfile -File $scriptPath -ByPeriod weekly -Since '2026-11-24') -join "`n"
        if ($LASTEXITCODE -ne 0) { throw "report-ledger.ps1 -ByPeriod weekly -Since '2026-11-24' 执行失败，exit=$LASTEXITCODE" }
        Assert-True ($weeklyTableOut.Contains('周期趋势统计（weekly）：', [StringComparison]::Ordinal)) '真实 ledger.csv -ByPeriod weekly 缺少趋势标题'
        Assert-True ($weeklyTableOut.Contains('2026-W48', [StringComparison]::Ordinal)) '真实 ledger.csv -ByPeriod weekly 缺少 2026-W48'
    }

    Test-Case 'stage_tag_breakdown_preserves_legacy_categories_and_distinguishes_stages' {
        Assert-True ((Get-LedgerTaskCategory 'stage7b-wechat-share-probe-20261205') -ceq 'wechat') 'stage7b-wechat-* 旧 category 必须保持 wechat（零漂移）'
        Assert-True ((Get-LedgerTaskCategory 'stage7b-m04-wechat-screenshot-r2-20261205') -ceq 'wechat') 'stage7b-m04-wechat-* 旧 category 必须保持 wechat（零漂移）'
        Assert-True ((Get-LedgerTaskCategory 'stage7b-other-probe') -ceq 'other') 'stage7b-other-probe 旧 category 必须保持 other'
        Assert-True ((Get-LedgerTaskCategory 'stage6b3a-notif-blocked-query-20261128') -ceq 'stage6') 'stage6b3a* 旧 category 必须保持 stage6'

        Assert-True ((Get-LedgerStageTag 'stage6a-console-readonly-20261127') -ceq 'stage6a') 'Get-LedgerStageTag stage6a 失败'
        Assert-True ((Get-LedgerStageTag 'stage6b1-lockscreen-notify-deny-20261127') -ceq 'stage6b1') 'Get-LedgerStageTag stage6b1 失败'
        Assert-True ((Get-LedgerStageTag 'stage6b3a-notif-blocked-query-20261128') -ceq 'stage6b3a') 'Get-LedgerStageTag stage6b3a 失败'
        Assert-True ((Get-LedgerStageTag 'stage7b-wechat-share-probe-20261205') -ceq 'stage7b') 'Get-LedgerStageTag stage7b 失败'
        Assert-True ((Get-LedgerStageTag 'STAGE70_smoke') -ceq 'stage70') 'Get-LedgerStageTag 应大小写不敏感并支持下划线分隔返回 stage70'
        Assert-True ((Get-LedgerStageTag 'stage7b') -ceq 'stage7b') 'Get-LedgerStageTag 纯 stage7b 应匹配'
        Assert-True ((Get-LedgerStageTag 'm3-daily-bili-20261205') -ceq '') '非 stage 前缀应返回空串'
        Assert-True ((Get-LedgerStageTag 'pa2553-wechat-draft-stage') -ceq '') '非起始 stage 字样应返回空串'
        Assert-True ((Get-LedgerStageTag '') -ceq '') '空串应返回空串'

        $stageCsvPath = Join-Path $scratch 'ledger-stages.csv'
        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-11-27T08:00:00,stage6a-console-readonly-20261127,1,codex,,1,2000,100,1000,0,,63,success,,,,
2026-11-27T09:00:00,stage6b1-intent-away-rebuild-20261127,1,codex,,1,1500,80,700,0,,20,fail,,,,verify-fail
2026-11-28T10:00:00,stage6b3a-notif-granted-readonly-20261128,1,codex,,1,1800,90,900,0,,22,success,,,,
2026-12-05T12:24:04,stage7b-wechat-share-probe-20261205,1,codex,,1,66435,450,55808,0,,27,success,,,,
2026-12-05T13:04:01,STAGE70-smoke-check,1,codex,,1,1000,50,500,0,,10,paused,,,,
2026-12-05T13:10:00,m3-daily-bili-20261205,1,codex,,1,3000,100,1500,0,,15,success,,,,
"@ | Set-Content -LiteralPath $stageCsvPath -Encoding utf8

        $stageData = Get-LedgerReportData -Path $stageCsvPath -BrainFilter 'codex'
        $stageNames = @($stageData.stage_breakdown | ForEach-Object { $_.category })
        Assert-True (($stageNames -join ',') -ceq 'stage6a,stage6b1,stage6b3a,stage70,stage7b') "stage_breakdown 排序不符：$($stageNames -join ',')"
        $wechatCat = @($stageData.categories | Where-Object { $_.category -ceq 'wechat' })[0]
        Assert-True ($null -ne $wechatCat -and $wechatCat.runs -eq 1) 'stage7b-wechat-* 在 categories 中仍应归属 wechat'

        $byStageOut = (& $pwshPath -NoProfile -File $scriptPath -LedgerPath $stageCsvPath -ByStage) -join "`n"
        if ($LASTEXITCODE -ne 0) { throw "report-ledger.ps1 -ByStage 执行失败，exit=$LASTEXITCODE" }
        Assert-True ($byStageOut.Contains('阶段细分统计：', [StringComparison]::Ordinal)) '-ByStage 缺少阶段细分统计标题'
        Assert-True ($byStageOut.Contains('stage6b3a', [StringComparison]::Ordinal) -and $byStageOut.Contains('stage7b', [StringComparison]::Ordinal)) '-ByStage 缺少预期阶段行'

        $byStageJsonOut = & $pwshPath -NoProfile -File $scriptPath -LedgerPath $stageCsvPath -ByStage -Json
        if ($LASTEXITCODE -ne 0) { throw "report-ledger.ps1 -ByStage -Json 执行失败，exit=$LASTEXITCODE" }
        $byStageParsed = ($byStageJsonOut -join "`n") | ConvertFrom-Json -Depth 8
        Assert-True ($byStageParsed.stage_breakdown.Count -eq 5) 'JSON stage_breakdown 数量应为 5'
    }

    Test-Case 'recent_days_mutex_with_since_and_window_cutoff' {
        $winCsvPath = Join-Path $scratch 'ledger-recent-days.csv'
        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-11-28T23:59:59,stage6b3a-before-window,1,codex,,1,1000,50,500,0,,10,success,,,,
2026-11-29T00:00:00,stage6b3a-on-cutoff,1,codex,,1,2000,100,1000,0,,20,success,,,,
2026-12-05T12:00:00,stage7b-wechat-share-probe-20261205,1,codex,,1,3000,150,1500,0,,30,success,,,,
"@ | Set-Content -LiteralPath $winCsvPath -Encoding utf8

        $refDate = [DateTime]::new(2026, 12, 5, 15, 0, 0)
        $winData = Get-LedgerReportData -Path $winCsvPath -RecentDays 7 -BrainFilter 'codex' -ReferenceDate $refDate
        Assert-True ($winData.since -ceq '2026-11-29') "RecentDays=7 截止日应为 2026-11-29，实际 $($winData.since)"
        Assert-True ($winData.matched_rows -eq 2) "RecentDays=7 应命中 2 条，实际 $($winData.matched_rows)"

        $mutexErr = $null
        try { Get-LedgerReportData -Path $winCsvPath -SinceDate '2026-11-29' -RecentDays 7 | Out-Null } catch { $mutexErr = $_ }
        Assert-True ($null -ne $mutexErr -and $mutexErr.Exception.Message -match '不能同时指定') 'Get-LedgerReportData 未拒绝 -Since 与 -RecentDays 同时指定'

        $badMutexOut = & $pwshPath -NoProfile -File $scriptPath -LedgerPath $winCsvPath -Since '2026-11-29' -RecentDays 7 2>&1
        Assert-True ($LASTEXITCODE -ne 0) 'CLI 同时指定 -Since 与 -RecentDays 应非零退出'
        Assert-True (($badMutexOut -join "`n") -match '不能同时指定') 'CLI 互斥报错消息不符'

        $realStageOut = & $pwshPath -NoProfile -File $scriptPath -ByStage -RecentDays 14 -Json
        if ($LASTEXITCODE -ne 0) { throw "真实 ledger.csv -ByStage -RecentDays 14 -Json 执行失败，exit=$LASTEXITCODE" }
        $realStageParsed = ($realStageOut -join "`n") | ConvertFrom-Json -Depth 8
        Assert-True ($null -ne $realStageParsed.stage_breakdown) '真实 ledger.csv JSON 缺少 stage_breakdown'
    }

    Test-Case 'uncached_tokens_failure_buckets_and_macro_batch_subcategory' {
        Assert-True ((Get-LedgerTaskCategory 'm3-daily-batch-morning-20261205-200000') -ceq 'macro') 'm3-daily-batch-* 应归类为 macro'
        Assert-True ((Get-LedgerMacroSubcategory 'm3-daily-batch-morning-20261205-200000') -ceq 'macro:batch') 'm3-daily-batch-* 应归类为 macro:batch'

        Assert-True ((Get-LedgerFailureBucket -Result 'success' -FailReason '' -Slug 'm3-ok') -ceq '') 'success 不应落入失败桶'
        Assert-True ((Get-LedgerFailureBucket -Result 'fail' -FailReason 'safety-denied' -Slug 'm3-x') -ceq 'policy_refusal') 'safety-denied 应归 policy_refusal'
        Assert-True ((Get-LedgerFailureBucket -Result 'timeout' -FailReason 'confirm-timeout' -Slug 'p0-x') -ceq 'policy_refusal') 'confirm-timeout 即使 result=timeout 也应归 policy_refusal'
        Assert-True ((Get-LedgerFailureBucket -Result 'fail' -FailReason 'perm-missing' -Slug 'stage6b3a-notif-unauth-20261128') -ceq 'policy_refusal') '负例 perm-missing 应归 policy_refusal'
        Assert-True ((Get-LedgerFailureBucket -Result 'fail' -FailReason 'perm-missing' -Slug 'm3-daily-notifications-20261205') -ceq 'runtime_failure') '日常意外 perm-missing 应归 runtime_failure'
        Assert-True ((Get-LedgerFailureBucket -Result 'fail' -FailReason 'verify-fail' -Slug 'm3-x') -ceq 'runtime_failure') 'verify-fail 应归 runtime_failure'
        Assert-True ((Get-LedgerFailureBucket -Result 'timeout' -FailReason 'dispatch-timeout' -Slug 'm3-x') -ceq 'unknown_interrupted') 'timeout 应归 unknown_interrupted'
        Assert-True ((Get-LedgerFailureBucket -Result 'fail' -FailReason 'reported-fail' -Slug 'm3-x' -Note 'executor=gateway | in-flight-tool-interrupted') -ceq 'unknown_interrupted') 'in-flight-tool-interrupted 应归 unknown_interrupted'

        $bucketCsvPath = Join-Path $scratch 'ledger-buckets.csv'
        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-12-05T10:00:00,m3-daily-batch-morning-20261205,1,codex,,4,60000,300,45000,0,,30,success,,,,
2026-12-05T10:05:00,m3-xhs-1,1,codex,,1,10000,100,15000,0,,20,success,,,,
2026-12-05T10:10:00,stage6b3a-notif-neg-test,1,codex,,1,10000,50,5000,0,,14,fail,,,,perm-missing
2026-12-05T10:15:00,m3-daily-bili-err,1,codex,,1,20000,100,10000,0,,25,fail,,,,verify-fail
2026-12-05T10:20:00,m3-daily-timeout,1,codex,,1,,,,,,180,timeout,,,,dispatch-timeout
"@ | Set-Content -LiteralPath $bucketCsvPath -Encoding utf8

        $bData = Get-LedgerReportData -Path $bucketCsvPath -BrainFilter 'codex'
        $ov = $bData.overall
        Assert-True ($ov.total_cache_read -eq 75000) "total_cache_read 应为 75000，实际 $($ov.total_cache_read)"
        Assert-True ($ov.total_uncached_in_tok -eq 30000) "total_uncached_in_tok 应为 30000（含 cache_read>in_tok 钳制为 0），实际 $($ov.total_uncached_in_tok)"
        Assert-True ($ov.avg_uncached_in_tok -eq 7500) "avg_uncached_in_tok 应为 7500，实际 $($ov.avg_uncached_in_tok)"
        Assert-True ($ov.policy_refusal -eq 1 -and $ov.runtime_failure -eq 1 -and $ov.unknown_interrupted -eq 1) '失败三分层计数不符'
        Assert-True ($ov.success_rate_pct -eq 40.0 -and $ov.operational_success_rate_pct -eq 50.0) "operational_success_rate_pct 应为 50.0，实际 $($ov.operational_success_rate_pct)"

        $batchSub = @($bData.macro_breakdown | Where-Object { $_.category -ceq 'macro:batch' })[0]
        Assert-True ($null -ne $batchSub -and $batchSub.runs -eq 1 -and $batchSub.total_uncached_in_tok -eq 15000) 'macro:batch 子类统计不符'
    }

    Write-Host "report ledger offline: $passed passed, 0 failed"
}
finally {
    if (Test-Path -LiteralPath $scratch) {
        Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
}
