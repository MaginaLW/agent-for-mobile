#Requires -Version 7.5
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)
. (Join-Path $PSScriptRoot 'test-helpers.ps1')

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$scriptPath = Join-Path $repoRoot 'scripts\report-ledger.ps1'
$pwshPath = (Get-Process -Id $PID).Path
. $scriptPath

$scratch = New-TestScratchDir (Join-Path $repoRoot '.checks') 'report-ledger-offline'
$hdr = 'time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason'
function New-Csv([string]$Name, [string[]]$Rows) {
    $p = Join-Path $scratch $Name
    Set-Content -LiteralPath $p -Value ((@($hdr) + $Rows) -join "`n") -Encoding utf8
    return $p
}

try {
    $csvPath = New-Csv 'ledger.csv' @(
        '2026-11-17T10:00:00,m1-xhs-old,1,codex,,1,10000,100,5000,0,,20,success,,,,',
        '2026-11-18T10:00:00,m1-xhs-new,1,codex,,1,20000,200,15000,0,,40,success,,,,',
        '2026-11-18T11:00:00,m1-xhs-fail,1,codex,,1,10000,100,0,0,,30,fail,,,,verify-fail',
        '2026-11-19T09:00:00,m1-taobao-order,1,codex,,1,,,,,,180,timeout,,,,dispatch-timeout',
        '2026-11-19T10:00:00,skill-macro-xhs,1,codex,,1,0,50,0,0,,12,success,,,,',
        '2026-11-19T11:00:00,legacy-claude,1,claude,sonnet,5,1000,100,0,0,0.2,10,success,,,,'
    )

    Test-Case 'filters_by_since_and_brain_and_handles_zero_and_empty_metrics' {
        $d = Get-LedgerReportData -Path $csvPath -SinceDate '2026-11-18' -BrainFilter 'codex'
        Assert-True ($d.total_rows -eq 6 -and $d.matched_rows -eq 4 -and $d.overall.success -eq 2 -and $d.overall.fail -eq 1 -and $d.overall.timeout -eq 1 -and $d.overall.success_rate_pct -eq 50.0) 'overall 指标不符'
        $xhs = @($d.categories | Where-Object category -ceq 'xhs')[0]
        Assert-True ($xhs.runs -eq 2 -and $xhs.avg_dur_s -eq 35.0 -and $xhs.avg_in_tok -eq 15000 -and $xhs.avg_cache_hit_pct -eq 37.5) 'xhs 统计不符'
        $mac = @($d.categories | Where-Object category -ceq 'macro')[0]
        Assert-True ($mac.runs -eq 1 -and $null -eq $mac.avg_cache_hit_pct) 'in_tok=0 时缓存命中率应为 null'
    }

    Test-Case 'categorizes_m3_stage6_system_social_and_excludes_kuaishou' {
        foreach ($pair in @(
            @('m3-taobao-readonly-prep-20261125','macro','macro:taobao'), @('m3-wechat-readonly-prep-20261125','macro','macro:wechat'),
            @('bili-readonly-browse','bili',''), @('stage6b1-intent-away-rebuild-20261127','stage6',''), @('stage6a-console-readonly-20261127','stage6',''),
            @('m3-kuaishou-readonly-20261129','macro','macro:other'), @('m3-daily-batch-morning-20261205-200000','macro','macro:batch'),
            @('stage7b-wechat-share-probe-20261205','wechat',''), @('stage7b-other-probe','other','')
        )) {
            Assert-True ((Get-LedgerTaskCategory $pair[0]) -ceq $pair[1]) "category 漂移：$($pair[0])"
            if ($pair[2]) { Assert-True ((Get-LedgerMacroSubcategory $pair[0]) -ceq $pair[2]) "macro sub 漂移：$($pair[0])" }
        }
        foreach ($sys in @('settings','calculator','clock','calendar','filemanager','notes','gallery','weather','recorder','browser','music','notifications','notif')) {
            Assert-True ((Get-LedgerMacroSubcategory "m3-$sys-readonly-20261129") -ceq 'macro:system') "macro:system 漏判：$sys"
        }
        foreach ($soc in @('douyin','zhihu','weibo')) {
            Assert-True ((Get-LedgerMacroSubcategory "m3-$soc-readonly-20261129") -ceq 'macro:social') "macro:social 漏判：$soc"
        }

        $p = New-Csv 'ledger-mix.csv' @(
            '2026-11-29T09:00:00,m3-taobao-readonly-prep,1,codex,,1,1000,50,500,0,,10,success,,,,',
            '2026-11-29T09:01:00,m3-bili-readonly-promote,1,codex,,1,1600,80,800,0,,18,paused,,,,',
            '2026-11-29T09:02:00,m3-weather-readonly,1,codex,,1,1000,50,500,0,,18,success,,,,',
            '2026-11-29T09:03:00,m3-notifications-readonly,1,codex,,1,1000,50,500,0,,16,fail,,,,perm-missing',
            '2026-11-29T09:04:00,m3-douyin-readonly,1,codex,,1,1500,80,700,0,,25,success,,,,',
            '2026-11-29T09:05:00,m3-kuaishou-excluded,1,codex,,1,900,40,300,0,,15,fail,,,,safety-denied',
            '2026-11-29T09:06:00,stage6a-console-readonly,1,codex,,1,2000,100,1000,0,,63,success,,,,',
            '2026-11-29T09:07:00,misc-other-run,1,codex,,1,500,20,100,0,,10,success,,,,'
        )
        $d = Get-LedgerReportData -Path $p -SinceDate '2026-11-29' -BrainFilter 'codex'
        $cats = @($d.categories | ForEach-Object category); $macs = @($d.macro_breakdown | ForEach-Object category)
        Assert-True ([Array]::IndexOf($cats,'stage6') -ge 0 -and [Array]::IndexOf($cats,'other') -gt [Array]::IndexOf($cats,'stage6')) 'stage6 应在 other 前'
        Assert-True ([Array]::IndexOf($macs,'macro:system') -lt [Array]::IndexOf($macs,'macro:social') -and [Array]::IndexOf($macs,'macro:social') -lt [Array]::IndexOf($macs,'macro:other')) 'macro 排序不符'
        $out = (& $pwshPath -NoProfile -File $scriptPath -LedgerPath $p -Since '2026-11-29' -ByMacro) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and $out -match '\bpaused\b' -and $out.Contains('macro:bili') -and $out.Contains('macro:social')) '-ByMacro CLI 输出异常'
    }

    Test-Case 'period_daily_weekly_and_invalid_time_handling' {
        Assert-True ((Get-LedgerPeriodKey '2026-11-29T23:59:59' 'weekly') -ceq '2026-W48' -and (Get-LedgerPeriodKey '2026-11-30T00:00:00' 'weekly') -ceq '2026-W49' -and
            (Get-LedgerPeriodKey '2026-11-29T10:00:00+08:00' 'daily') -ceq '2026-11-29' -and (Get-LedgerPeriodKey 'bad' 'daily') -ceq 'unknown' -and (Get-LedgerPeriodKey $null 'weekly') -ceq 'unknown') 'PeriodKey 异常'

        $dp = New-Csv 'ledger-daily.csv' @(
            '2026-11-28T10:00:00,m3-weather,1,codex,,1,10000,100,5000,0,,20,success,,,,',
            '2026-11-28T11:00:00,m3-douyin,1,codex,,1,20000,250,15000,0,,40,paused,,,,',
            '2026-11-28T12:00:00,m3-xhs,1,codex,,1,30000,150,0,0,,30,fail,,,,verify-fail',
            '2026-11-29T09:00:00,m3-music,1,codex,,1,,,,,,15,timeout,,,,dispatch-timeout'
        )
        $dd = Get-LedgerReportData -Path $dp -SinceDate '2026-11-28' -Period 'daily'
        Assert-True ((@($dd.period_breakdown | ForEach-Object category) -join ',') -ceq '2026-11-28,2026-11-29') 'daily 排序不符'
        $d28 = $dd.period_breakdown[0]; $d29 = $dd.period_breakdown[1]
        Assert-True ($d28.runs -eq 3 -and $d28.total_in_tok -eq 60000 -and $d28.total_out_tok -eq 500 -and $d28.avg_in_tok -eq 20000 -and $d28.avg_cache_hit_pct -eq 41.7 -and $d28.median_dur_s -eq 30.0) '2026-11-28 统计不符'
        Assert-True ($d29.runs -eq 1 -and $d29.total_in_tok -is [int64] -and $d29.total_in_tok -eq 0) '空 token 应为 [int64]0'
        $out = (& $pwshPath -NoProfile -File $scriptPath -LedgerPath $dp -Since '2026-11-28' -ByPeriod daily) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and $out.Contains('周期趋势统计（daily）：') -and $out.Contains('total_in_tok')) '-ByPeriod daily CLI 异常'

        $bp = New-Csv 'ledger-badtime.csv' @('not-a-ts,m3-a,1,codex,,1,1000,50,500,0,,10,success,,,,', ',m3-b,1,codex,,1,2000,100,1000,0,,20,fail,,,,verify-fail', '2026-11-30T10:00:00,m3-c,1,codex,,1,3000,150,1500,0,,30,success,,,,')
        $bd = Get-LedgerReportData -Path $bp -Period 'daily'
        Assert-True ((@($bd.period_breakdown | ForEach-Object category) -join ',') -ceq '2026-11-30,unknown' -and $bd.period_breakdown[1].runs -eq 2 -and $bd.period_breakdown[1].total_in_tok -eq 3000) 'unknown 分桶不符'
        Assert-Throws { Get-LedgerReportData -Path $csvPath -SinceDate '2026/11/18' } 'YYYY-MM-DD'
        Assert-Throws { Get-LedgerReportData -Path $csvPath -Period 'monthly' }
        $badCli = & $pwshPath -NoProfile -File $scriptPath -LedgerPath $csvPath -ByPeriod monthly 2>&1
        Assert-True ($LASTEXITCODE -ne 0 -and ($badCli -join "`n") -match 'ValidateSet|monthly') '非法 -ByPeriod 未被 CLI 拒绝'
    }

    Test-Case 'stage_breakdown_recent_days_mutex_and_failure_buckets' {
        foreach ($st in @(@('stage6a-x','stage6a'),@('stage6b3a-x','stage6b3a'),@('STAGE70_smoke','stage70'),@('stage7b','stage7b'),@('m3-x',''),@('pa2553-stage',''),@('',''))) {
            Assert-True ((Get-LedgerStageTag $st[0]) -ceq $st[1]) "StageTag 异常：$($st[0])"
        }
        $sp = New-Csv 'ledger-stages.csv' @(
            '2026-11-28T23:59:59,stage6a-old,1,codex,,1,1000,50,500,0,,10,success,,,,',
            '2026-11-29T00:00:00,stage6b3a-notif-neg-test,1,codex,,1,10000,50,5000,0,,14,fail,,,,perm-missing',
            '2026-12-05T10:00:00,m3-daily-batch-morning-20261205,1,codex,,4,60000,300,45000,0,,30,success,,,,',
            '2026-12-05T10:05:00,m3-xhs-1,1,codex,,1,10000,100,15000,0,,20,success,,,,',
            '2026-12-05T10:15:00,stage7b-wechat-share-probe,1,codex,,1,20000,100,10000,0,,25,fail,,,,verify-fail',
            '2026-12-05T10:20:00,STAGE70-timeout,1,codex,,1,,,,,,180,timeout,,,,dispatch-timeout'
        )
        $ref = [DateTime]::new(2026, 12, 5, 15, 0, 0)
        $sd = Get-LedgerReportData -Path $sp -RecentDays 7 -ReferenceDate $ref
        Assert-True ($sd.since -ceq '2026-11-29' -and $sd.matched_rows -eq 5) 'RecentDays=7 截断异常'
        Assert-True ((@($sd.stage_breakdown | ForEach-Object category) -join ',') -ceq 'stage6b3a,stage70,stage7b') 'stage_breakdown 异常'
        $ov = $sd.overall
        Assert-True ($ov.total_cache_read -eq 75000 -and $ov.total_uncached_in_tok -eq 30000 -and $ov.avg_uncached_in_tok -eq 7500 -and
            $ov.policy_refusal -eq 1 -and $ov.runtime_failure -eq 1 -and $ov.unknown_interrupted -eq 1 -and
            $ov.success_rate_pct -eq 40.0 -and $ov.operational_success_rate_pct -eq 50.0) 'uncached/失败分层/运维成功率不符'
        Assert-Throws { Get-LedgerReportData -Path $sp -SinceDate '2026-11-29' -RecentDays 7 } '不能同时指定'
        $mut = & $pwshPath -NoProfile -File $scriptPath -LedgerPath $sp -Since '2026-11-29' -RecentDays 7 2>&1
        Assert-True ($LASTEXITCODE -ne 0 -and ($mut -join "`n") -match '不能同时指定') 'CLI 互斥失败'
        foreach ($fb in @(
            @('success','','m3-ok','',''), @('fail','safety-denied','m3-x','','policy_refusal'),
            @('timeout','confirm-timeout','p0-x','','policy_refusal'), @('fail','perm-missing','stage6b3a-notif-unauth','','policy_refusal'),
            @('fail','perm-missing','m3-daily-notifications','','runtime_failure'), @('fail','verify-fail','m3-x','','runtime_failure'),
            @('timeout','dispatch-timeout','m3-x','','unknown_interrupted'), @('fail','reported-fail','m3-x','in-flight-tool-interrupted','unknown_interrupted')
        )) { Assert-True ((Get-LedgerFailureBucket $fb[0] $fb[1] $fb[2] $fb[3]) -ceq $fb[4]) "bucket 异常：$($fb -join '/')" }
    }

    Test-Case 'real_ledger_cli_json_and_period_smoke' {
        $j1 = (& $pwshPath -NoProfile -File $scriptPath -Since '2026-11-27' -ByMacro -ByPeriod daily -Json) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0) '真实 ledger JSON 失败'
        $p1 = $j1 | ConvertFrom-Json -Depth 8
        Assert-True ($p1.matched_rows -ge 1 -and $null -ne $p1.overall.PSObject.Properties['paused'] -and $p1.period_breakdown.Count -ge 1) '真实 ledger 字段缺失'
        $cats = @($p1.categories | ForEach-Object category); $macs = @($p1.macro_breakdown | ForEach-Object category)
        Assert-True ('stage6' -in $cats -and 'macro:system' -in $macs) '真实 ledger 缺少 stage6/macro:system'
        $w = (& $pwshPath -NoProfile -File $scriptPath -ByPeriod weekly -Since '2026-11-24') -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and $w.Contains('周期趋势统计（weekly）：') -and $w.Contains('2026-W48')) '真实 ledger weekly 异常'
        $rs = (& $pwshPath -NoProfile -File $scriptPath -ByStage -RecentDays 14 -Json) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and $null -ne ($rs | ConvertFrom-Json -Depth 8).stage_breakdown) '真实 ledger -ByStage -RecentDays 失败'
    }

    Test-Case 'preserves_array_contract_for_zero_and_single_group_under_strictmode' {
        $onePath = New-Csv 'ledger-one.csv' @('2026-12-06T11:00:00,m3-weather,1,codex,,1,1000,50,500,0,,10,success,,,,')
        $d1 = Get-LedgerReportData -Path $onePath -SinceDate '2026-12-06' -Period 'daily'
        Assert-True ($d1.categories -is [object[]] -and $d1.categories.Count -eq 1 -and
            $d1.macro_breakdown -is [object[]] -and $d1.macro_breakdown.Count -eq 1 -and
            $d1.stage_breakdown -is [object[]] -and $d1.stage_breakdown.Count -eq 0 -and
            $d1.period_breakdown -is [object[]] -and $d1.period_breakdown.Count -eq 1 -and
            $d1.fail_reasons -is [object[]] -and $d1.fail_reasons.Count -eq 0) '0/1 项分组必须保持数组契约'
        $cli1 = (& $pwshPath -NoProfile -File $scriptPath -LedgerPath $onePath -Since '2026-12-06' -ByMacro -ByStage -ByPeriod daily) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and $cli1.Contains('macro:system') -and -not $cli1.Contains('阶段细分统计')) '单行无 stage CLI 渲染失败'
        $j1 = (& $pwshPath -NoProfile -File $scriptPath -LedgerPath $onePath -Since '2026-12-06' -ByMacro -ByStage -ByPeriod daily -Json) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and $j1 -match '"stage_breakdown":\s*\[\s*\]' -and $j1 -match '"macro_breakdown":\s*\[') '0/1 项 JSON 数组契约退化'
    }

    Write-Host "report ledger offline: $passed passed, 0 failed"
} finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}
