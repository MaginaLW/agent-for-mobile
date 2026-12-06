#Requires -Version 7.5
<#
提交前一键校验：scripts/check.ps1 [-SkipGradle] [-FastContentOnly] [-Clean] [-Shards N]
#>
[CmdletBinding()]
param(
    [switch]$SkipGradle,
    [switch]$FastContentOnly,
    [switch]$Clean,
    [ValidateRange(0, 16)][int]$Shards = 0
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$OutputEncoding = [Text.Encoding]::UTF8

$RepoRoot = Split-Path $PSScriptRoot -Parent
$LogDir = Join-Path $RepoRoot '.checks'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$PwshPath = (Get-Process -Id $PID).Path
. (Join-Path $PSScriptRoot 'lib\dev-env.ps1')

function Get-RunnerOfflinePassedCount {
    param([Parameter(Mandatory)][AllowEmptyString()][AllowEmptyCollection()][string[]]$Summaries)
    if ($Summaries.Count -eq 0) { throw 'runner 没有任何套件汇总。' }
    $total = 0L; $matched = -1L
    for ($i = 0; $i -lt $Summaries.Count; $i++) {
        $line = $Summaries[$i]
        if ($line -cnotmatch '\A离线监督式 runner：([1-9][0-9]*) passed, 0 failed(?:（分片 ([1-9][0-9]*)/([1-9][0-9]*)，另 (0|[1-9][0-9]*) 条归其它分片）)?\z') {
            throw "runner 汇总缺失、空跑或失败：$line"
        }
        $passed = [long]$Matches[1]
        if ($Summaries.Count -eq 1) { if ($Matches.ContainsKey(2)) { throw '顺序 runner 不应携带分片标签。' } }
        else {
            if (-not $Matches.ContainsKey(2) -or [long]$Matches[2] -ne ($i + 1) -or [long]$Matches[3] -ne $Summaries.Count) {
                throw 'runner 分片身份或分片总数不一致。'
            }
            $cc = $passed + [long]$Matches[4]
            if ($matched -ge 0 -and $matched -ne $cc) { throw 'runner 各分片看到的用例总数不一致。' }
            $matched = $cc
        }
        $total += $passed
    }
    if ($matched -ge 0 -and $total -ne $matched) { throw 'runner 分片通过数未覆盖全部用例。' }
    return $total
}

if ($Clean) {
    Write-Host '清场：' -ForegroundColor Cyan
    Write-Host '  注意：这一步会停掉本机**所有** Gradle/Kotlin 构建 daemon，其它项目正在跑的构建会被中断。' -ForegroundColor Yellow
    Write-Host "  构建 daemon → $(Stop-DevEnvGradleDaemon -RepoRoot $RepoRoot -Aggressive)"
    $sweep = Clear-DevEnvStaleFixture
    Write-Host "  残留跑测目录 → 删除 $($sweep.Removed) 个" -NoNewline
    if ($sweep.Failed.Count -gt 0) { Write-Host "，$($sweep.Failed.Count) 个删不掉（仍被占用）" -ForegroundColor Yellow } else { Write-Host '' }
    Get-ChildItem -LiteralPath $LogDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    Write-Host "  .checks/ 日志 → 已清空`n`n清场后：$((Get-DevEnvSnapshot).Text)"
    exit 0
}

$results = [Collections.Generic.List[object]]::new()

function Invoke-Check([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Body) {
    Write-Host "▶ $Name" -ForegroundColor Cyan
    $started = [DateTime]::UtcNow; $ok = $false; $detail = ''
    try { $detail = [string](& $Body); $ok = $true } catch { $detail = $_.Exception.Message }
    $elapsed = [int]([DateTime]::UtcNow - $started).TotalSeconds
    $results.Add([pscustomobject]@{ Name = $Name; Ok = $ok; Seconds = $elapsed; Detail = $detail })
    Write-Host "  $(if ($ok) { 'PASS' } else { 'FAIL' })  ${elapsed}s $detail" -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
}

function Invoke-Logged {
    param([Parameter(Mandatory)][string]$LogName, [Parameter(Mandatory)][string]$FilePath, [Parameter(Mandatory)][string[]]$Arguments,
          [string[]]$FailurePatterns = @('FAILED','FAILURE','error:','Exception','failed'))
    $logPath = Join-Path $LogDir $LogName
    & $FilePath @Arguments *>&1 | Set-Content -LiteralPath $logPath -Encoding utf8
    $ec = $LASTEXITCODE
    if ($ec -ne 0) {
        $pat = ($FailurePatterns | ForEach-Object { [regex]::Escape($_) }) -join '|'
        $lines = @(Select-String -LiteralPath $logPath -Pattern $pat | Select-Object -Last 12 | ForEach-Object { $_.Line.Trim() })
        if ($lines.Count -eq 0) { $lines = @(Get-Content -LiteralPath $logPath -Tail 12) }
        throw ("退出码 $ec，完整日志 .checks/$LogName`n    " + ($lines -join "`n    "))
    }
    return $logPath
}

function Get-LastMeaningfulLine([Parameter(Mandatory)][string]$Path) {
    $line = @(Get-Content -LiteralPath $Path | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) | Select-Object -Last 1
    return $(if ($null -eq $line) { '' } else { $line.Trim() })
}

function Get-GitDiffCheckIssues {
    param([Parameter(Mandatory)][string]$RepoRoot, [switch]$Cached)
    $scope = if ($Cached) { 'index' } else { '工作树' }
    $base = @('-C', $RepoRoot, 'diff') + $(if ($Cached) { @('--cached') } else { @() })
    $output = @(& git @base --check -- 2>&1); $ec = $LASTEXITCODE
    if ($ec -eq 0) { return }
    $changed = @(& git @base --name-only -- 2>$null)
    if ($LASTEXITCODE -ne 0) { throw "${scope}：git diff --name-only 执行失败（原始输出已隐藏）。" }
    $pathSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($cp in $changed) { [void]$pathSet.Add([string]$cp) }
    $issues = [Collections.Generic.List[string]]::new()
    foreach ($line in $output) {
        if ($line -notmatch '^(.+):[0-9]+: (.+)$' -or -not $pathSet.Contains($matches[1])) { continue }
        $path = $matches[1]
        $rule = switch -Regex ($matches[2]) {
            '^trailing whitespace\.$' { 'trailing whitespace'; break }
            '^new blank line at EOF\.$' { 'new blank line at EOF'; break }
            '^space before tab in indent\.$' { 'space before tab in indent'; break }
            '^leftover conflict marker\.?$' { 'leftover conflict marker'; break }
            default { 'git diff --check violation' }
        }
        $issues.Add("${scope}：${path}：$rule")
    }
    if ($issues.Count -eq 0) { throw "${scope}：git diff --check 执行失败（退出码 $ec；原始输出已隐藏）。" }
    return $issues.ToArray()
}

Write-Host "仓库：$RepoRoot`n日志：$LogDir" -ForegroundColor DarkGray
$startSnapshot = Get-DevEnvSnapshot
Write-Host "机器：$($startSnapshot.Text)`n" -ForegroundColor DarkGray
if (-not $startSnapshot.Healthy) { Write-Host "提示：环境信息不完整或负担偏高；可用内存未知时默认顺序运行监督式 runner。`n" -ForegroundColor Yellow }

Invoke-Check '空白字符与冲突标记（工作树 + index）' {
    $issues = @(Get-GitDiffCheckIssues -RepoRoot $RepoRoot) + @(Get-GitDiffCheckIssues -RepoRoot $RepoRoot -Cached)
    if ($issues.Count -gt 0) { throw ($issues -join "`n  ") }
    'clean'
}

if (-not $FastContentOnly) {
    foreach ($suite in @(
        @('提交内容双视图离线测试', 'check-git-content-offline'),
        @('离线环境与构建隔离', 'dev-env-offline'),
        @('派单离线测试', 'dispatch-offline'),
        @('派单台账离线测试', 'dispatch-ledger-offline'),
        @('技能包与守卫同步离线测试', 'skillpack-sync-offline'),
        @('本地测试台离线测试', 'local-testbench-offline'),
        @('台账统计离线测试', 'report-ledger-offline'),
        @('网关冷态起服离线测试', 'bootstrap-gateway-offline'),
        @('日常只读编排离线测试', 'run-daily-readonly-offline'),
        @('日常额度与健康仪表盘离线测试', 'report-daily-dashboard-offline'),
        @('微信受控快捷工作流离线测试', 'run-wechat-controlled-offline')
    )) {
        $title = $suite[0]; $id = $suite[1]
        Invoke-Check $title {
            Invoke-Logged -LogName "$id.log" -FilePath $PwshPath -Arguments @('-NoProfile', '-File', (Join-Path $RepoRoot "scripts\tests\$id.ps1")) | Out-Null
            Get-LastMeaningfulLine (Join-Path $LogDir "$id.log")
        }
    }

    if ($SkipGradle) {
        Write-Host '跳过 gradle（-SkipGradle）：Kotlin 侧未验证。' -ForegroundColor Yellow
        $results.Add([pscustomobject]@{ Name = 'Android JVM/Lint/构建'; Ok = $null; Seconds = 0; Detail = '已跳过' })
    } else {
        Invoke-Check 'Android JVM/Lint/构建' {
            $gradlew = Join-Path $RepoRoot 'app\gradlew.bat'
            if (-not (Test-Path -LiteralPath $gradlew -PathType Leaf)) { throw "缺少 gradle wrapper：$gradlew" }
            Invoke-Logged -LogName 'gradle.log' -FilePath $gradlew -Arguments @(
                '-p', (Join-Path $RepoRoot 'app'), ':gateway:testDebugUnitTest', ':gateway:testReleaseUnitTest',
                ':gateway:lintDebug', ':gateway:lintRelease', ':gateway:assembleDebug', ':gateway:assembleRelease',
                '--offline', '--no-daemon', '-Pkotlin.compiler.execution.strategy=in-process',
                '--dependency-verification=strict', '--console=plain'
            ) | Out-Null
            'gateway testDebug + testRelease + lintDebug/lintRelease + assembleDebug/assembleRelease'
        }
    }

    Invoke-Check '监督式 runner 离线测试' {
        $suite = Join-Path $RepoRoot 'scripts\tests\p0-supervised-runner-offline.ps1'
        $shards = $Shards
        if ($shards -le 0) {
            $free = (Get-DevEnvSnapshot).FreeMemoryMb
            $shards = if ($free -ge 3072) { 3 } elseif ($free -ge 2048) { 2 } else { 1 }
        }
        if ($shards -eq 1) {
            Write-Host '  分片：1（顺序跑）' -ForegroundColor DarkGray
            Invoke-Logged -LogName 'runner-offline.log' -FilePath $PwshPath -Arguments @('-NoProfile', '-File', $suite) | Out-Null
            $passed = Get-RunnerOfflinePassedCount -Summaries @((Get-LastMeaningfulLine (Join-Path $LogDir 'runner-offline.log')))
            return "顺序，合计 $passed passed"
        }
        Write-Host "  分片：$shards（并行；复现用 -Shards 1）" -ForegroundColor DarkGray
        $running = foreach ($idx in 1..$shards) {
            $si = [Diagnostics.ProcessStartInfo]::new()
            $si.FileName = $PwshPath; $si.UseShellExecute = $false; $si.CreateNoWindow = $true
            $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true; $si.RedirectStandardInput = $true
            foreach ($a in @('-NoProfile','-File',$suite,'-ShardCount',"$shards",'-ShardIndex',"$idx")) { $si.ArgumentList.Add($a) }
            $p = [Diagnostics.Process]::new(); $p.StartInfo = $si
            if (-not $p.Start()) { throw "分片 $idx 启动失败。" }
            $p.StandardInput.Close()
            [pscustomobject]@{ Index=$idx; Process=$p; LogPath=(Join-Path $LogDir "runner-offline.shard$idx.log"); Stdout=$p.StandardOutput.ReadToEndAsync(); Stderr=$p.StandardError.ReadToEndAsync() }
        }
        $failures = [Collections.Generic.List[string]]::new(); $summaries = [Collections.Generic.List[string]]::new()
        foreach ($sh in $running) {
            $sh.Process.WaitForExit()
            Set-Content -LiteralPath $sh.LogPath -Value ($sh.Stdout.GetAwaiter().GetResult() + "`n" + $sh.Stderr.GetAwaiter().GetResult()) -Encoding utf8
            $ec = $sh.Process.ExitCode; $sh.Process.Dispose()
            $summaries.Add((Get-LastMeaningfulLine $sh.LogPath))
            if ($ec -ne 0) { $failures.Add("分片 $($sh.Index) 退出码 $ec，日志 .checks/$(Split-Path $sh.LogPath -Leaf)") }
        }
        if ($failures.Count -gt 0) { throw ($failures -join "`n    ") }
        $passed = Get-RunnerOfflinePassedCount -Summaries $summaries.ToArray()
        "$shards 片并行，合计 $passed passed"
    }
}

Invoke-Check '凭据扫描' {
    $issues = [Collections.Generic.List[string]]::new()
    & git -C $RepoRoot ls-files --error-unmatch 'configs/gateway-mcp.json' *>$null
    if ($LASTEXITCODE -eq 0) { $issues.Add('configs/gateway-mcp.json 被 git 跟踪。') }
    & git -C $RepoRoot check-ignore -q -- 'configs/gateway-mcp.json'
    if ($LASTEXITCODE -ne 0) { $issues.Add('configs/gateway-mcp.json 未被 gitignore 覆盖。') }

    $reviewedPublicUrls = @(
        'https://developers.vivo.com/doc/d/7e7e3a6fe5c24a3cb175259e03ade6c9'
        'https://developers.vivo.com/doc/d/866218ac92f9437d86a7da059e6183bd'
        'https://developers.vivo.com/doc/d/a74d0ce7896bd3a9a143691aecfe2fa9'
        'https://developers.vivo.com/doc/d/b086bd7df65f408c8708d29d9500d678'
    )
    $publicUrlPattern = '(?:^|[\s(<''"])(?<url>' + (($reviewedPublicUrls | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?=$|[\s)>''"])'
    foreach ($view in @(@{ Scope='工作树'; Mode='--untracked' }, @{ Scope='index'; Mode='--cached' })) {
        $rawPaths = @(& git -C $RepoRoot -c core.quotepath=false grep -zlIE $view.Mode '(^|[^0-9A-Za-z_])[0-9a-f]{32}([^0-9A-Za-z_]|$)' -- . 2>$null)
        if ($LASTEXITCODE -notin @(0, 1)) { throw "$($view.Scope)：git grep 执行失败。" }
        foreach ($path in ($rawPaths -join "`n").Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
            try {
                if ($view.Mode -ceq '--cached') {
                    $lines = @(& git -C $RepoRoot show (':' + $path) 2>$null)
                    if ($LASTEXITCODE -ne 0) { throw 'index read failed' }
                    $content = $lines -join "`n"
                } else {
                    $content = [IO.File]::ReadAllText((Join-Path $RepoRoot $path), [Text.UTF8Encoding]::new($false, $true))
                }
                $publicOffsets = [Collections.Generic.HashSet[int]]::new()
                foreach ($um in [regex]::Matches($content, $publicUrlPattern)) {
                    $u = $um.Groups['url']; [void]$publicOffsets.Add($u.Index + $u.Length - 32)
                }
                $ms = [regex]::Matches($content, '(?<![0-9A-Za-z_])[0-9a-f]{32}(?![0-9A-Za-z_])')
                if ($ms.Count -eq 0) { throw 'candidate parse mismatch' }
                foreach ($m in $ms) {
                    if (-not $publicOffsets.Contains($m.Index)) { $issues.Add("$($view.Scope)：${path}：32 位裸 hex"); break }
                }
            } catch { throw "$($view.Scope)：${path}：凭据候选读取失败。" }
        }
    }
    if ($issues.Count -gt 0) { throw ($issues -join "`n  ") }
    'gateway-mcp.json 未入库且被忽略；无未经复核的 32 位裸 hex 命中'
}

Write-Host "`n================ 汇总 ================"
foreach ($item in $results) {
    $tag = if ($null -eq $item.Ok) { 'SKIP' } elseif ($item.Ok) { 'PASS' } else { 'FAIL' }
    Write-Host ("{0,-4}  {1,-28} {2,4}s" -f $tag, $item.Name, $item.Seconds) -ForegroundColor $(if ($null -eq $item.Ok) { 'Yellow' } elseif ($item.Ok) { 'Green' } else { 'Red' })
}
$failed = @($results | Where-Object { $_.Ok -eq $false })
$skipped = @($results | Where-Object { $null -eq $_.Ok })
if ($failed.Count -gt 0) { Write-Host "`n$($failed.Count) 项失败，完整日志在 .checks/。" -ForegroundColor Red; exit 1 }
if ($skipped.Count -gt 0) { Write-Host "`n全部通过，但有 $($skipped.Count) 项跳过——不等于全绿。" -ForegroundColor Yellow; exit 0 }
Write-Host "`n全部通过。" -ForegroundColor Green
exit 0
