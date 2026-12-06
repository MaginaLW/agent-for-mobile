#Requires -Version 7.5
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)
. (Join-Path $PSScriptRoot 'test-helpers.ps1')

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$scriptPath = Join-Path $repoRoot 'scripts\report-daily-dashboard.ps1'
$pwshPath = (Get-Process -Id $PID).Path
. $scriptPath

$scratch = New-TestScratchDir (Join-Path $repoRoot '.checks') 'report-daily-dashboard-offline'
$hdr = 'time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason'

function New-BatchJson {
    param([string]$Dir,[string]$Stamp,[string]$Tag,[string]$StartedAt,[bool]$Ok,[string]$ShortCircuit='',
          [int]$Planned=2,[int]$Executed=2,[int]$Success=2,[int]$Fail=0,[int]$Skipped=0,[int]$NotExecuted=0,
          [int64]$InTok=10000,[int64]$OutTok=200,[string]$SessionMode='',[hashtable]$ExtraTotals=@{})
    $tot = [ordered]@{ planned=$Planned; executed=$Executed; success=$Success; fail=$Fail; paused=0; skipped=$Skipped; not_executed=$NotExecuted; total_dur_s=30; total_in_tok=$InTok; total_out_tok=$OutTok }
    foreach ($k in $ExtraTotals.Keys) { $tot[$k] = $ExtraTotals[$k] }
    $obj = [ordered]@{ schema_version=1; batch_id="daily-$Stamp-$Tag"; run_stamp=$Stamp; started_at=$StartedAt; mode="suite:$Tag"; tag=$Tag; ok=$Ok; gateway_lifecycle='cold_started_and_stopped'; short_circuit_reason=$ShortCircuit; totals=$tot; items=@() }
    if ($SessionMode) { $obj['session_mode'] = $SessionMode }
    [IO.File]::WriteAllText((Join-Path $Dir "daily-$Stamp-$Tag.json"), ($obj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
}

try {
    $ref = [DateTime]::new(2026, 12, 5, 16, 0, 0)

    Test-Case 'aggregates_window_separates_batches_and_attempts_and_caps_recent_10' {
        $td = Join-Path $scratch 't-norm'; New-Item -ItemType Directory -Path $td -Force | Out-Null
        $lp = Join-Path $scratch 'l-norm.csv'
        Set-Content -LiteralPath $lp -Encoding utf8 -Value ((@($hdr) + @(
            '2026-11-28T23:59:59,m3-daily-weather-20261128,1,codex,,1,9000,90,4500,0,,15,success,,,,',
            '2026-11-29T10:00:00,m3-daily-settings-20261129,1,codex,,1,10000,100,5000,0,,20,success,,,,',
            '2026-11-30T11:00:00,m3-daily-bili-20261130,1,codex,,1,20000,200,10000,0,,25,fail,,,,verify-fail',
            '2026-12-01T12:00:00,m3-daily-jd-20261201,1,codex,,1,30000,300,15000,0,,30,paused,,,,',
            '2026-12-02T13:00:00,stage7b-wechat-share-probe-20261202,1,codex,,1,40000,400,20000,0,,40,timeout,,,,dispatch-timeout',
            '2026-12-05T14:00:00,stage7b-m04-wechat-screenshot-20261205,1,codex,,1,,,,,,10,preflight-fail,,,,preflight-offline',
            '2026-12-05T15:00:00,legacy-claude-row,1,claude,,1,99999,999,0,0,,10,success,,,,'
        )) -join "`n")

        New-BatchJson $td '20261128-090000' 'old' '2026-11-28T09:00:00' $true
        for ($i = 1; $i -le 10; $i++) {
            $day = if ($i -le 2) { '2026-11-29' } else { '2026-12-0' + (($i % 5) + 1) }
            $hh = '{0:D2}' -f $i
            New-BatchJson $td "$($day.Replace('-',''))-${hh}0000" "ok$i" "${day}T${hh}:00:00" $true
        }
        New-BatchJson $td '20261205-200000' 'sc1' '2026-12-05T20:00:00' $false 'safety-short-circuit:filemanager(safety-denied)' 3 2 1 1 1 0
        New-BatchJson $td '20261205-210000' 'bootfail' '2026-12-05T21:00:00' $false 'batch-bootstrap-failed:device_unavailable' 3 0 0 0 0 3

        $d = Get-DailyDashboardData -Days 7 -Brain 'codex' -LedgerPath $lp -TracesDir $td -ReferenceDate $ref
        $b = $d.batches; $a = $d.attempts
        Assert-True ($d.schema_version -eq 1 -and $d.since -ceq '2026-11-29' -and $d.days -eq 7) '窗口元数据不符'
        Assert-True ($b.total_batches -eq 12 -and $b.ok_batches -eq 10 -and $b.failed_batches -eq 2 -and $b.short_circuited_batches -eq 2 -and
            $b.total_planned_items -eq 26 -and $b.total_executed_items -eq 22 -and $b.total_not_executed_items -eq 3 -and
            $b.batch_success_rate_pct -eq 83.3 -and $b.recent_batches.Count -eq 10 -and $b.recent_batches[0].batch_id -ceq 'daily-20261205-210000-bootfail') 'batches 统计不符'
        Assert-True ($a.runs -eq 5 -and $a.success -eq 1 -and $a.fail -eq 1 -and $a.paused -eq 1 -and $a.timeout -eq 1 -and $a.preflight_fail -eq 1 -and
            $a.success_rate_pct -eq 20.0 -and $a.total_in_tok -eq 100000 -and $a.total_out_tok -eq 1000 -and $a.avg_in_tok -eq 25000 -and
            $a.avg_cache_hit_pct -eq 50.0 -and $a.daily_trend.Count -eq 5 -and $a.macro_breakdown.Count -eq 3 -and
            $a.stage_breakdown.Count -eq 1 -and $a.stage_breakdown[0].category -ceq 'stage7b' -and $a.top_fail_reasons.Count -eq 3) 'attempts 统计不符'
    }

    Test-Case 'tolerates_malformed_batch_json_and_empty_inputs' {
        $td = Join-Path $scratch 't-bad'; New-Item -ItemType Directory -Path $td -Force | Out-Null
        $el = Join-Path $scratch 'l-empty.csv'; Set-Content -LiteralPath $el -Value $hdr -Encoding utf8
        New-BatchJson $td '20261205-100000' 'good' '2026-12-05T10:00:00' $true
        @{ 'daily-20261205-010000-corrupt.json'='{bad'; 'daily-20261205-020000-v2.json'='{"schema_version":2,"batch_id":"b2","totals":{"planned":1}}'; 'daily-20261205-030000-nototals.json'='{"schema_version":1,"batch_id":"b3"}'; 'daily-broken-empty.json'=''; 'daily-20261101-010000-oldbad.json'='{old' }.GetEnumerator() | ForEach-Object { Set-Content -LiteralPath (Join-Path $td $_.Key) -Value $_.Value -Encoding utf8 }
        $d = Get-DailyDashboardData -Days 7 -LedgerPath $el -TracesDir $td -ReferenceDate $ref
        Assert-True ($d.batches.total_batches -eq 1 -and $d.batches.malformed_batch_files.Count -eq 4 -and 'daily-20261101-010000-oldbad.json' -notin $d.batches.malformed_batch_files) '损坏 JSON 统计不符'
        foreach ($mf in $d.batches.malformed_batch_files) { Assert-True (-not $mf.Contains('\') -and -not $mf.Contains('/')) "仅允许文件名：$mf" }

        $emptyTd = Join-Path $scratch 't-empty'; New-Item -ItemType Directory -Path $emptyTd -Force | Out-Null
        $d0 = Get-DailyDashboardData -Days 7 -LedgerPath (Join-Path $scratch 'missing.csv') -TracesDir $emptyTd -ReferenceDate $ref
        Assert-True ($d0.batches.total_batches -eq 0 -and $d0.attempts.runs -eq 0 -and $null -eq $d0.attempts.avg_in_tok) '空态指标不符'
        Assert-Contains (Format-DailyDashboardMarkdown $d0) '暂无符合窗口的 schema_version=1 批次 JSON'
    }

    Test-Case 'validates_days_and_since_arguments' {
        $el = Join-Path $scratch 'l-empty.csv'; $mt = Join-Path $scratch 't-miss'
        Assert-Throws { Get-DailyDashboardData -Days 14 -Since '2026-11-29' -LedgerPath $el -TracesDir $mt -ReferenceDate $ref } '不能同时指定'
        Assert-Throws { Get-DailyDashboardData -Since '2026/11/29' -LedgerPath $el -TracesDir $mt -ReferenceDate $ref } 'YYYY-MM-DD'
        Assert-Throws { Get-DailyDashboardData -Since '2026-02-30' -LedgerPath $el -TracesDir $mt -ReferenceDate $ref } '无效'
        $m = & $pwshPath -NoProfile -File $scriptPath -Days 14 -Since '2026-11-29' -LedgerPath $el -TracesDir $mt 2>&1
        Assert-True ($LASTEXITCODE -ne 0 -and ($m -join "`n") -match '不能同时指定') 'CLI 互斥失败'
        $null = & $pwshPath -NoProfile -File $scriptPath -Days 0 -LedgerPath $el -TracesDir $mt 2>&1
        Assert-True ($LASTEXITCODE -ne 0) '-Days 0 应被拒绝'
        $so = (& $pwshPath -NoProfile -File $scriptPath -Since '2026-11-29' -LedgerPath $el -TracesDir $mt -Json) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and ($so | ConvertFrom-Json -Depth 8).since -ceq '2026-11-29') '仅 -Since 失败'
    }

    Test-Case 'desensitizes_output_and_mixed_legacy_single_session_and_real_smoke' {
        $td = Join-Path $scratch 't-leak'; New-Item -ItemType Directory -Path $td -Force | Out-Null
        $lp = Join-Path $scratch 'l-leak.csv'
        $hex = ('deadbeef' * 4); $bearer = 'Bearer secretDashboardTok123'
        Set-Content -LiteralPath $lp -Encoding utf8 -Value "$hdr`n2026-12-05T10:00:00,m3-daily-weather-20261205,1,codex,,1,1000,50,500,0,,10,fail,,X:\SecretUser\dump.txt,,$bearer $hex /Users/alice/key.json"
        New-BatchJson $td '20261205-100000' 'leak' '2026-12-05T10:00:00' $false "err $bearer $hex X:\SecretUser\dump.txt /Users/alice/key.json" 1 1 0 1
        $om = Join-Path $scratch 'out\d.md'; $oj = Join-Path $scratch 'out\d.json'
        $cm = (& $pwshPath -NoProfile -File $scriptPath -Days 7 -LedgerPath $lp -TracesDir $td -ReferenceDate $ref -OutputPath $om) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0) 'CLI md 导出失败'
        $cj = (& $pwshPath -NoProfile -File $scriptPath -Days 7 -LedgerPath $lp -TracesDir $td -ReferenceDate $ref -Json -OutputPath $oj) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0) 'CLI json 导出失败'
        foreach ($txt in @($cm, $cj, (Get-Content -LiteralPath $om -Raw), (Get-Content -LiteralPath $oj -Raw))) {
            foreach ($sec in @('secretDashboardTok123', $hex, 'X:\SecretUser', '/Users/alice', $scratch, $repoRoot)) { Assert-NotContains $txt $sec "泄露：$sec" }
        }
        Assert-Contains $cj '<redacted-hex>'; Assert-Contains $cj 'Bearer <redacted>'

        # 混存 legacy + single-session + 失败分层
        $mt = Join-Path $scratch 't-mix'; New-Item -ItemType Directory -Path $mt -Force | Out-Null
        $ml = Join-Path $scratch 'l-mix.csv'
        Set-Content -LiteralPath $ml -Encoding utf8 -Value "$hdr`n2026-12-05T09:00:00,m3-daily-batch-morning-20261205,1,codex,,4,68000,380,48000,0,,31,success,,,,`n2026-12-05T09:05:00,stage6b3a-notif-neg-20261205,1,codex,,1,12000,80,6000,0,,14,fail,,,,perm-missing"
        New-BatchJson $mt '20261205-080000' 'legacy' '2026-12-05T08:00:00' $true '' 2 2 2 0 0 0 50000 250
        New-BatchJson $mt '20261205-090000' 'morning' '2026-12-05T09:00:00' $true '' 4 4 4 0 0 0 68000 380 'single-session' @{ dispatch_count=1; total_cache_read=48000; total_uncached_in_tok=20000 }
        $dm = Get-DailyDashboardData -Days 7 -Brain 'codex' -LedgerPath $ml -TracesDir $mt -ReferenceDate $ref
        Assert-True ($dm.batches.total_batches -eq 2 -and $dm.batches.total_dispatch_count -eq 3 -and $dm.batches.total_uncached_in_tok -eq 20000 -and
            $dm.batches.recent_batches[0].session_mode -ceq 'single-session' -and $dm.batches.recent_batches[1].session_mode -ceq 'per-task' -and
            $dm.attempts.policy_refusal -eq 1 -and $dm.attempts.total_uncached_in_tok -eq 26000 -and $dm.attempts.operational_success_rate_pct -eq 100.0) '混存统计不符'
        $mdm = Format-DailyDashboardMarkdown $dm
        Assert-Contains $mdm '排除策略拒绝运行成功率'; Assert-Contains $mdm 'total_uncached_in=26000'

        # 真实 ledger smoke
        $rj = (& $pwshPath -NoProfile -File $scriptPath -Days 14 -Json) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and ($rj | ConvertFrom-Json -Depth 8).schema_version -eq 1) '真实 ledger JSON smoke 失败'
        $rm = (& $pwshPath -NoProfile -File $scriptPath -Days 14) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and $rm.Contains('日常只读健康与额度仪表盘')) '真实 ledger Markdown smoke 失败'
    }

    Write-Host "report daily dashboard offline: $passed passed, 0 failed"
} finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}
