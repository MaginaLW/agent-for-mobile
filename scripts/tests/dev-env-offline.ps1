#Requires -Version 7.5
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. (Join-Path $PSScriptRoot 'test-helpers.ps1')
. (Join-Path $PSScriptRoot '..\lib\dev-env.ps1')

function Get-DevEnvStaleFixture {}
function Get-CimInstance {
    param($ClassName, $Filter, $ErrorAction)
    if ($script:cimMode -eq 'denied') { throw 'CIM unavailable' }
    if ($script:cimMode -eq 'empty') { return }
    if ($ClassName -eq 'Win32_OperatingSystem') { [pscustomobject]@{ FreePhysicalMemory = $script:freeKb } }
    else { [pscustomobject]@{ CommandLine = 'GradleDaemon'; ProcessId = 123 }; [pscustomobject]@{ CommandLine = 'unrelated JVM'; ProcessId = 456 } }
}

$script:cimMode = 'available'; $script:freeKb = 8 * 1024 * 1024
Test-Case 'healthy snapshot keeps measured values' {
    $s = Get-DevEnvSnapshot
    Assert-True ($s.FreeMemoryMb -eq 8192 -and $s.BuildDaemons -eq 1 -and $s.Healthy) '正常环境测量丢失。'
}
$script:freeKb = 1024 * 1024
Test-Case 'low memory stays unhealthy' {
    $s = Get-DevEnvSnapshot
    Assert-True ($s.FreeMemoryMb -eq 1024 -and -not $s.Healthy) '低内存被误报健康。'
}
foreach ($mode in @('denied', 'empty')) {
    $script:cimMode = $mode
    Test-Case "$mode memory remains unknown" {
        $s = Get-DevEnvSnapshot
        Assert-True ($null -eq $s.FreeMemoryMb -and -not $s.Healthy -and $s.Text.Contains('可用内存 未知')) '未知内存语义异常。'
        if ($mode -eq 'denied') { Assert-True ($null -eq $s.BuildDaemons -and $s.Text.Contains('构建 daemon 未知')) '失败查询不能伪装为零 daemon。' }
        else { Assert-True ($s.BuildDaemons -eq 0) '成功查询无进程应为零 daemon。' }
    }
}

$ast = Get-CheckAst (Join-Path $PSScriptRoot '..\check.ps1')
. (Import-AstFunction $ast 'Get-RunnerOfflinePassedCount')

function Invoke-Logged { param($LogName, $FilePath, $Arguments) $script:loggedArguments = $Arguments }
function Test-Path { param($LiteralPath, $PathType) return $true }
function Stop-DevEnvGradleDaemon { throw '常规检查不得停止共享构建 daemon。' }
function Get-LastMeaningfulLine { '离线监督式 runner：1 passed, 0 failed' }
$RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$LogDir = Join-Path $RepoRoot '.checks'; $PwshPath = 'unused-pwsh'; $SkipGradle = $false; $Shards = 0; $script:cimMode = 'denied'

Test-Case 'runner uses one shard when memory unavailable and leaves shared daemons alone' {
    Assert-True ((& (Get-CheckBlock $ast '监督式 runner 离线测试')) -eq '顺序，合计 1 passed') '未知内存未保守串行运行。'
    Assert-True ($script:loggedArguments -notcontains '-ShardCount') '串行模式不应启动分片。'
}
Test-Case 'Gradle checks use offline one-shot build without compiler daemon' {
    $null = & (Get-CheckBlock $ast 'Android JVM/Lint/构建')
    foreach ($a in @('--offline','--no-daemon','-Pkotlin.compiler.execution.strategy=in-process','--dependency-verification=strict')) {
        Assert-True ($script:loggedArguments -contains $a) "缺少构建参数：$a"
    }
}

# 吸收原 check-summary-offline.ps1 的 9 条 runner 汇总契约用例
$shards = @(
    '离线监督式 runner：29 passed, 0 failed（分片 1/3，另 57 条归其它分片）',
    '离线监督式 runner：29 passed, 0 failed（分片 2/3，另 57 条归其它分片）',
    '离线监督式 runner：28 passed, 0 failed（分片 3/3，另 58 条归其它分片）'
)
Test-Case 'sequential and sharded producer summaries accepted' {
    Assert-True ((Get-RunnerOfflinePassedCount @('离线监督式 runner：86 passed, 0 failed')) -eq 86) 'sequential count'
    Assert-True ((Get-RunnerOfflinePassedCount $shards) -eq 86) 'sharded count'
}
foreach ($bad in @(
    @('missing summary', @(''), '汇总缺失'),
    @('zero tests', @('离线监督式 runner：0 passed, 0 failed'), '空跑'),
    @('nonzero failed', @('离线监督式 runner：86 passed, 1 failed'), '失败'),
    @('duplicate shard', @($shards[0], $shards[0], $shards[2]), '分片身份'),
    @('missing shard', @($shards[0], $shards[1]), '分片身份'),
    @('unequal totals', @($shards[0], $shards[1], $shards[2].Replace('58 条', '57 条')), '用例总数'),
    @('incomplete coverage', @($shards[0], $shards[1], $shards[2].Replace('28 passed', '27 passed').Replace('58 条', '59 条')), '未覆盖')
)) {
    Test-Case "runner summary rejects $($bad[0])" { Assert-Throws { Get-RunnerOfflinePassedCount $bad[1] } $bad[2] }
}

Write-Host "dev env offline: $passed passed, 0 failed"
