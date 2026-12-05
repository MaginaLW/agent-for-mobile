#Requires -Version 7.5
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$scriptPath = Join-Path $repoRoot 'scripts\report-daily-dashboard.ps1'
$pwshPath = (Get-Process -Id $PID).Path
. $scriptPath

$passed = 0
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Assert-Throws([scriptblock]$Body, [string]$ExpectedPattern) {
    $err = $null
    try { & $Body | Out-Null } catch { $err = $_ }
    Assert-True ($null -ne $err) "预期抛出异常 /$ExpectedPattern/，但实际未抛出。"
    Assert-True ($err.Exception.Message -match $ExpectedPattern) "异常消息不匹配 /$ExpectedPattern/：$($err.Exception.Message)"
}
function Test-Case([string]$Name, [scriptblock]$Body) {
    & $Body
    $script:passed++
}

$scratch = Join-Path $repoRoot ('.checks\report-daily-dashboard-offline-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $scratch -Force | Out-Null

function New-BatchJsonFixture {
    param(
        [string]$Dir,
        [string]$Stamp,
        [string]$Tag,
        [string]$StartedAt,
        [bool]$Ok,
        [string]$ShortCircuit = '',
        [int]$Planned = 2,
        [int]$Executed = 2,
        [int]$Success = 2,
        [int]$Fail = 0,
        [int]$Paused = 0,
        [int]$Skipped = 0,
        [int]$NotExecuted = 0,
        [int64]$InTok = 10000,
        [int64]$OutTok = 200
    )
    $obj = [pscustomobject]@{
        schema_version       = 1
        batch_id             = "daily-$Stamp-$Tag"
        run_stamp            = $Stamp
        started_at           = $StartedAt
        mode                 = "suite:$Tag"
        tag                  = $Tag
        ok                   = $Ok
        gateway_lifecycle    = 'cold_started_and_stopped'
        short_circuit_reason = $ShortCircuit
        totals               = [pscustomobject]@{
            planned       = $Planned
            executed      = $Executed
            success       = $Success
            fail          = $Fail
            paused        = $Paused
            skipped       = $Skipped
            not_executed  = $NotExecuted
            total_dur_s   = 30
            total_in_tok  = $InTok
            total_out_tok = $OutTok
        }
        items                = @()
    }
    $path = Join-Path $Dir "daily-$Stamp-$Tag.json"
    [IO.File]::WriteAllText($path, ($obj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
}

try {
    $refDate = [DateTime]::new(2026, 12, 5, 16, 0, 0)

    Test-Case 'aggregates_window_separates_batches_and_attempts_and_caps_recent_10' {
        $tracesDir = Join-Path $scratch 'traces-normal'
        New-Item -ItemType Directory -Path $tracesDir -Force | Out-Null
        $ledgerPath = Join-Path $scratch 'ledger-normal.csv'

        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-11-28T23:59:59,m3-daily-weather-20261128,1,codex,,1,9000,90,4500,0,,15,success,,,,
2026-11-29T10:00:00,m3-daily-settings-20261129,1,codex,,1,10000,100,5000,0,,20,success,,,,
2026-11-30T11:00:00,m3-daily-bili-20261130,1,codex,,1,20000,200,10000,0,,25,fail,,,,verify-fail
2026-12-01T12:00:00,m3-daily-jd-20261201,1,codex,,1,30000,300,15000,0,,30,paused,,,,
2026-12-02T13:00:00,stage7b-wechat-share-probe-20261202,1,codex,,1,40000,400,20000,0,,40,timeout,,,,dispatch-timeout
2026-12-05T14:00:00,stage7b-m04-wechat-screenshot-20261205,1,codex,,1,,,,,,10,preflight-fail,,,,preflight-offline
2026-12-05T15:00:00,legacy-claude-row,1,claude,,1,99999,999,0,0,,10,success,,,,
"@ | Set-Content -LiteralPath $ledgerPath -Encoding utf8

        # 窗口外（2026-11-28 < 2026-11-29）
        New-BatchJsonFixture -Dir $tracesDir -Stamp '20261128-090000' -Tag 'old' -StartedAt '2026-11-28T09:00:00' -Ok $true
        # 窗口内 12 个批次（测试 recent_batches 上限 10 条）
        for ($i = 1; $i -le 10; $i++) {
            $day = if ($i -le 2) { '2026-11-29' } else { '2026-12-0' + (($i % 5) + 1) }
            $stampDay = $day.Replace('-', '')
            $hh = ('{0:D2}' -f $i)
            New-BatchJsonFixture -Dir $tracesDir -Stamp "${stampDay}-${hh}0000" -Tag "ok$i" -StartedAt "${day}T${hh}:00:00" -Ok $true -Planned 2 -Executed 2 -Success 2
        }
        New-BatchJsonFixture -Dir $tracesDir -Stamp '20261205-200000' -Tag 'sc1' -StartedAt '2026-12-05T20:00:00' -Ok $false -ShortCircuit 'safety-short-circuit:filemanager(safety-denied)' -Planned 3 -Executed 2 -Success 1 -Fail 1 -Skipped 1 -NotExecuted 0
        New-BatchJsonFixture -Dir $tracesDir -Stamp '20261205-210000' -Tag 'bootfail' -StartedAt '2026-12-05T21:00:00' -Ok $false -ShortCircuit 'batch-bootstrap-failed:device_unavailable' -Planned 3 -Executed 0 -Success 0 -Fail 0 -Skipped 0 -NotExecuted 3

        $dash = Get-DailyDashboardData -Days 7 -Brain 'codex' -LedgerPath $ledgerPath -TracesDir $tracesDir -ReferenceDate $refDate
        Assert-True ($dash.schema_version -eq 1) 'dashboard schema_version 应为 1'
        Assert-True ($dash.since -ceq '2026-11-29' -and $dash.days -eq 7) '7 天窗口起始日应为 2026-11-29'

        # batches 验证（严格排除窗口外 11-28）
        $b = $dash.batches
        Assert-True ($b.total_batches -eq 12) "total_batches 应为 12，实际 $($b.total_batches)"
        Assert-True ($b.ok_batches -eq 10 -and $b.failed_batches -eq 2 -and $b.short_circuited_batches -eq 2) 'ok/failed/short_circuited 批次数不符'
        Assert-True ($b.total_planned_items -eq 26 -and $b.total_executed_items -eq 22 -and $b.total_not_executed_items -eq 3) 'planned/executed/not_executed 条目累计不符'
        Assert-True ($b.batch_success_rate_pct -eq 83.3) "batch_success_rate_pct 应为 83.3，实际 $($b.batch_success_rate_pct)"
        Assert-True ($b.recent_batches.Count -eq 10) "recent_batches 最多应保留 10 条，实际 $($b.recent_batches.Count)"
        Assert-True ($b.recent_batches[0].batch_id -ceq 'daily-20261205-210000-bootfail') 'recent_batches 应按最新时间降序排列'

        # attempts 验证（严格与 batches 分离）
        $a = $dash.attempts
        Assert-True ($a.runs -eq 5 -and $a.success -eq 1 -and $a.fail -eq 1 -and $a.paused -eq 1 -and $a.timeout -eq 1 -and $a.preflight_fail -eq 1) 'attempts 计数不符'
        Assert-True ($a.success_rate_pct -eq 20.0) "attempts success_rate_pct 应为 20.0，实际 $($a.success_rate_pct)"
        Assert-True ($a.total_in_tok -eq 100000 -and $a.total_out_tok -eq 1000) 'attempts token 汇总不符'
        Assert-True ($a.avg_in_tok -eq 25000 -and $a.avg_cache_hit_pct -eq 50.0) 'attempts 均值统计不符'
        Assert-True ($a.daily_trend.Count -eq 5) "daily_trend 应有 5 天，实际 $($a.daily_trend.Count)"
        Assert-True ($a.macro_breakdown.Count -eq 3) "macro_breakdown 应有 3 个子桶，实际 $($a.macro_breakdown.Count)"
        Assert-True ($a.stage_breakdown.Count -eq 1 -and $a.stage_breakdown[0].category -ceq 'stage7b' -and $a.stage_breakdown[0].runs -eq 2) 'stage_breakdown 应识别 stage7b 共 2 条'
        Assert-True ($a.top_fail_reasons.Count -eq 3) 'top_fail_reasons 应有 3 条'
    }

    Test-Case 'tolerates_malformed_batch_json_without_crashing' {
        $tracesDir = Join-Path $scratch 'traces-malformed'
        New-Item -ItemType Directory -Path $tracesDir -Force | Out-Null
        $emptyLedger = Join-Path $scratch 'ledger-empty-rows.csv'
        Set-Content -LiteralPath $emptyLedger -Value 'time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason' -Encoding utf8

        New-BatchJsonFixture -Dir $tracesDir -Stamp '20261205-100000' -Tag 'good' -StartedAt '2026-12-05T10:00:00' -Ok $true
        Set-Content -LiteralPath (Join-Path $tracesDir 'daily-20261205-010000-corrupt.json') -Value '{not valid json' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $tracesDir 'daily-20261205-020000-v2.json') -Value '{"schema_version":2,"batch_id":"b2","totals":{"planned":1}}' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $tracesDir 'daily-20261205-030000-nototals.json') -Value '{"schema_version":1,"batch_id":"b3"}' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $tracesDir 'daily-broken-empty.json') -Value '' -Encoding utf8
        # 窗口外损坏 JSON 应直接忽略不计入当前窗口
        Set-Content -LiteralPath (Join-Path $tracesDir 'daily-20261101-010000-oldbad.json') -Value '{old corrupt' -Encoding utf8

        $dash = Get-DailyDashboardData -Days 7 -LedgerPath $emptyLedger -TracesDir $tracesDir -ReferenceDate $refDate
        Assert-True ($dash.batches.total_batches -eq 1) '有效批次应为 1'
        Assert-True ($dash.batches.malformed_batch_files.Count -eq 4) "应记录 4 个窗口内损坏文件，实际 $($dash.batches.malformed_batch_files.Count)"
        foreach ($mf in $dash.batches.malformed_batch_files) {
            Assert-True (-not $mf.Contains('\') -and -not $mf.Contains('/')) "malformed_batch_files 仅允许文件名，不得含路径：$mf"
        }
        Assert-True ('daily-20261101-010000-oldbad.json' -notin $dash.batches.malformed_batch_files) '窗口外损坏 JSON 不得计入当前窗口'
    }

    Test-Case 'validates_days_and_since_arguments' {
        $emptyLedger = Join-Path $scratch 'ledger-empty-rows.csv'
        $missingTraces = Join-Path $scratch 'traces-missing'

        Assert-Throws {
            Get-DailyDashboardData -Days 14 -Since '2026-11-29' -LedgerPath $emptyLedger -TracesDir $missingTraces -ReferenceDate $refDate
        } '不能同时指定'
        Assert-Throws {
            Get-DailyDashboardData -Since '2026/11/29' -LedgerPath $emptyLedger -TracesDir $missingTraces -ReferenceDate $refDate
        } 'YYYY-MM-DD'
        Assert-Throws {
            Get-DailyDashboardData -Since '2026-02-30' -LedgerPath $emptyLedger -TracesDir $missingTraces -ReferenceDate $refDate
        } '无效'

        $badCliMutex = & $pwshPath -NoProfile -File $scriptPath -Days 14 -Since '2026-11-29' -LedgerPath $emptyLedger -TracesDir $missingTraces 2>&1
        Assert-True ($LASTEXITCODE -ne 0) 'CLI 同时指定 -Days 与 -Since 应非零退出'
        Assert-True (($badCliMutex -join "`n") -match '不能同时指定') 'CLI 互斥错误消息不符'

        $badRange = & $pwshPath -NoProfile -File $scriptPath -Days 0 -LedgerPath $emptyLedger -TracesDir $missingTraces 2>&1
        Assert-True ($LASTEXITCODE -ne 0) '-Days 0 应被 ValidateRange 拒绝'

        $sinceOnlyOut = & $pwshPath -NoProfile -File $scriptPath -Since '2026-11-29' -LedgerPath $emptyLedger -TracesDir $missingTraces -Json
        Assert-True ($LASTEXITCODE -eq 0) "仅指定 -Since 应正常执行，exit=$LASTEXITCODE"
        $sinceOnlyParsed = ($sinceOnlyOut -join "`n") | ConvertFrom-Json -Depth 8
        Assert-True ($sinceOnlyParsed.since -ceq '2026-11-29') '仅指定 -Since 时 since 不符'
    }

    Test-Case 'handles_empty_dir_and_missing_ledger_gracefully' {
        $emptyTraces = Join-Path $scratch 'traces-empty'
        New-Item -ItemType Directory -Path $emptyTraces -Force | Out-Null
        $missingLedger = Join-Path $scratch 'nonexistent-ledger.csv'

        $dash = Get-DailyDashboardData -Days 7 -LedgerPath $missingLedger -TracesDir $emptyTraces -ReferenceDate $refDate
        Assert-True ($dash.batches.total_batches -eq 0 -and $dash.batches.batch_success_rate_pct -eq 0.0) '空目录 batches 应全 0'
        Assert-True ($dash.attempts.runs -eq 0 -and $dash.attempts.success_rate_pct -eq 0.0 -and $dash.attempts.total_in_tok -eq 0) '缺失台账 attempts 应全 0'
        Assert-True ($null -eq $dash.attempts.avg_in_tok -and $null -eq $dash.attempts.avg_cache_hit_pct) '空台账均值指标应为 null'

        $mdOut = Format-DailyDashboardMarkdown -Dashboard $dash
        Assert-True ($mdOut.Contains('暂无符合窗口的 schema_version=1 批次 JSON', [StringComparison]::Ordinal)) '空目录 Markdown 应输出友好空态'
    }

    Test-Case 'desensitizes_output_and_never_leaks_local_paths_or_credentials' {
        $tracesDir = Join-Path $scratch 'traces-leak-check'
        New-Item -ItemType Directory -Path $tracesDir -Force | Out-Null
        $ledgerLeak = Join-Path $scratch 'ledger-leak.csv'
        $fakeHex = ('deadbeef' * 4)
        $fakeBearer = 'Bearer secretDashboardTok123'
        $fakeWinPath = 'X:\SecretUser\private\dump.txt'
        $fakeUnixPath = '/Users/alice/private/key.json'

        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-12-05T10:00:00,m3-daily-weather-20261205,1,codex,,1,1000,50,500,0,,10,fail,,$fakeWinPath,,$fakeBearer $fakeHex $fakeUnixPath
"@ | Set-Content -LiteralPath $ledgerLeak -Encoding utf8

        New-BatchJsonFixture -Dir $tracesDir -Stamp '20261205-100000' -Tag 'leak' -StartedAt '2026-12-05T10:00:00' -Ok $false -ShortCircuit "err $fakeBearer $fakeHex $fakeWinPath $fakeUnixPath" -Planned 1 -Executed 1 -Success 0 -Fail 1

        $outMdPath = Join-Path $scratch 'out\dashboard.md'
        $outJsonPath = Join-Path $scratch 'out\dashboard.json'

        $cliMd = (& $pwshPath -NoProfile -File $scriptPath -Days 7 -LedgerPath $ledgerLeak -TracesDir $tracesDir -ReferenceDate $refDate -OutputPath $outMdPath) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0) 'CLI Markdown 导出失败'
        $cliJson = (& $pwshPath -NoProfile -File $scriptPath -Days 7 -LedgerPath $ledgerLeak -TracesDir $tracesDir -ReferenceDate $refDate -Json -OutputPath $outJsonPath) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0) 'CLI JSON 导出失败'

        $fileMd = Get-Content -LiteralPath $outMdPath -Raw -Encoding utf8
        $fileJson = Get-Content -LiteralPath $outJsonPath -Raw -Encoding utf8

        foreach ($text in @($cliMd, $cliJson, $fileMd, $fileJson)) {
            Assert-True (-not $text.Contains('secretDashboardTok123', [StringComparison]::Ordinal)) '输出不得泄露 Bearer 凭据'
            Assert-True (-not $text.Contains($fakeHex, [StringComparison]::Ordinal)) '输出不得泄露 32 位裸 hex token'
            Assert-True (-not $text.Contains('X:\SecretUser', [StringComparison]::Ordinal)) '输出不得泄露 Windows 本机路径'
            Assert-True (-not $text.Contains('/Users/alice', [StringComparison]::Ordinal)) '输出不得泄露 Unix 本机路径'
            Assert-True (-not $text.Contains($scratch, [StringComparison]::OrdinalIgnoreCase)) '输出不得泄露测试临时目录路径'
            Assert-True (-not $text.Contains($repoRoot, [StringComparison]::OrdinalIgnoreCase)) '输出不得泄露仓库本机绝对路径'
        }
        Assert-True ($cliJson.Contains('<redacted-hex>', [StringComparison]::Ordinal) -and $cliJson.Contains('Bearer <redacted>', [StringComparison]::Ordinal)) 'JSON 应保留脱敏占位符'
    }

    Test-Case 'smoke_against_real_ledger' {
        $realJsonOut = (& $pwshPath -NoProfile -File $scriptPath -Days 14 -Json) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0) "真实 ledger -Days 14 -Json 失败，exit=$LASTEXITCODE"
        $parsed = $realJsonOut | ConvertFrom-Json -Depth 8
        Assert-True ($parsed.schema_version -eq 1) '真实 ledger JSON schema_version 不符'
        Assert-True ($null -ne $parsed.batches -and $null -ne $parsed.attempts) '真实 ledger JSON 缺少 batches/attempts'

        $realMdOut = (& $pwshPath -NoProfile -File $scriptPath -Days 14) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0) "真实 ledger -Days 14 Markdown 失败，exit=$LASTEXITCODE"
        Assert-True ($realMdOut.Contains('日常只读健康与额度仪表盘', [StringComparison]::Ordinal)) '真实 ledger Markdown 缺少标题'
    }

    Test-Case 'supports_mixed_legacy_and_single_session_batches_with_failure_buckets' {
        $mixTraces = Join-Path $scratch 'traces-mixed'
        New-Item -ItemType Directory -Path $mixTraces -Force | Out-Null
        $mixLedger = Join-Path $scratch 'ledger-mixed.csv'
        @"
time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason
2026-12-05T09:00:00,m3-daily-batch-morning-20261205,1,codex,,4,68000,380,48000,0,,31,success,,,,
2026-12-05T09:05:00,stage6b3a-notif-neg-20261205,1,codex,,1,12000,80,6000,0,,14,fail,,,,perm-missing
"@ | Set-Content -LiteralPath $mixLedger -Encoding utf8

        # 旧版批次 JSON（无 session_mode / dispatch_count / total_uncached_in_tok）
        New-BatchJsonFixture -Dir $mixTraces -Stamp '20261205-080000' -Tag 'legacy' -StartedAt '2026-12-05T08:00:00' -Ok $true -Planned 2 -Executed 2 -Success 2 -InTok 50000 -OutTok 250
        # 新版 single-session 批次 JSON
        $ssBatch = [pscustomobject]@{
            schema_version       = 1
            batch_id             = 'daily-20261205-090000-morning'
            run_stamp            = '20261205-090000'
            started_at           = '2026-12-05T09:00:00'
            mode                 = 'suite:morning'
            tag                  = 'morning'
            session_mode         = 'single-session'
            ok                   = $true
            gateway_lifecycle    = 'cold_started_and_stopped'
            short_circuit_reason = ''
            totals               = [pscustomobject]@{
                planned               = 4
                executed              = 4
                dispatch_count        = 1
                success               = 4
                fail                  = 0
                paused                = 0
                skipped               = 0
                not_executed          = 0
                total_dur_s           = 31
                total_in_tok          = 68000
                total_cache_read      = 48000
                total_uncached_in_tok = 20000
                total_out_tok         = 380
            }
            items                = @()
        }
        [IO.File]::WriteAllText((Join-Path $mixTraces 'daily-20261205-090000-morning.json'), ($ssBatch | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

        $dash = Get-DailyDashboardData -Days 7 -Brain 'codex' -LedgerPath $mixLedger -TracesDir $mixTraces -ReferenceDate $refDate
        Assert-True ($dash.batches.total_batches -eq 2 -and $dash.batches.total_dispatch_count -eq 3 -and $dash.batches.total_uncached_in_tok -eq 20000) '混存批次 dispatch_count 或 uncached_in_tok 汇总不符'
        Assert-True ($dash.batches.recent_batches[0].session_mode -ceq 'single-session' -and $dash.batches.recent_batches[1].session_mode -ceq 'per-task') '新旧批次 session_mode 兼容不符'
        Assert-True ($dash.attempts.policy_refusal -eq 1 -and $dash.attempts.runtime_failure -eq 0 -and $dash.attempts.unknown_interrupted -eq 0) 'attempts 失败分层不符'
        Assert-True ($dash.attempts.total_uncached_in_tok -eq 26000 -and $dash.attempts.operational_success_rate_pct -eq 100.0) 'attempts 未缓存 token 或排除策略拒绝成功率不符'

        $md = Format-DailyDashboardMarkdown -Dashboard $dash
        Assert-True ($md.Contains('排除策略拒绝运行成功率', [StringComparison]::Ordinal) -and $md.Contains('total_uncached_in=26000', [StringComparison]::Ordinal)) 'Markdown 仪表盘缺少分层指标'
    }

    Write-Host "report daily dashboard offline: $passed passed, 0 failed"
}
finally {
    if (Test-Path -LiteralPath $scratch) {
        Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
}
