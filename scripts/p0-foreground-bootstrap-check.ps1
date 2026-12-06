#Requires -Version 7
# 冷启动自举（ForegroundWindowTracker.bootstrapFromWindow）零 token 真机验证。
# 退出码：0=passed / 3=not_reproduced / 4=unavailable / 1=failed 或环境问题。
[CmdletBinding()]
param(
    [switch]$Provision,
    [string]$RepoRootOverride,
    [string]$AdbPath = 'adb',
    [string]$HealthProbePath = '',
    [int]$A11yBindTimeoutSec = 45,
    [int]$SettleSec = 5,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$OutputEncoding = [Text.Encoding]::UTF8

$RepoRoot = [IO.Path]::GetFullPath($(if ([string]::IsNullOrWhiteSpace($RepoRootOverride)) { Split-Path $PSScriptRoot -Parent } else { $RepoRootOverride }))
. (Join-Path $RepoRoot 'scripts\lib\p0-device-provision.ps1')

if ($DryRun) {
    Write-Host "[DryRun] 冷启动自举检查：provision=$([bool]$Provision) settle=${SettleSec}s"
    Write-Host '[DryRun] 不连接设备、不重绑无障碍、不读取任何设备状态。'
    exit 0
}

function Read-P0ForegroundDiagnostics {
    param([Parameter(Mandatory)][string]$ConfigPath, [int]$Port = 8848, [int]$TimeoutSec = 20)
    try { return Invoke-P0McpTool -ConfigPath $ConfigPath -ToolName 'foreground_app' -Port $Port -TimeoutSec $TimeoutSec }
    catch { return $null }
}

$session = $null
$exitCode = 1
try {
    $session = Start-P0DeviceProvision -RepoRoot $RepoRoot -AdbPath $AdbPath -Provision:$Provision `
        -HealthProbePath $HealthProbePath -A11yBindTimeoutSec $A11yBindTimeoutSec

    Start-P0TargetApp -Session $session
    Start-Sleep -Seconds $SettleSec
    if (-not (Test-P0TargetAppForeground -Session $session)) {
        throw 'setup-fail：微信未停在前台，无法构造“服务重启时屏幕静止”的场景。'
    }
    $before = Get-P0ForegroundIdentityKind -Data (Read-P0ForegroundDiagnostics -ConfigPath $session.ConfigPath)
    Write-Host "重绑前身份来源：$before"

    Write-Host '重绑无障碍服务（此后不再触碰任何窗口）...'
    Invoke-P0AccessibilityRebind -Session $session
    if (-not (Wait-P0AccessibilityBound -Session $session -TimeoutSec $A11yBindTimeoutSec)) {
        throw 'setup-fail：重绑后 gateway 无障碍服务未 bound/connected。'
    }
    Start-Sleep -Seconds $SettleSec

    $afterData = Read-P0ForegroundDiagnostics -ConfigPath $session.ConfigPath
    $after = Get-P0ForegroundIdentityKind -Data $afterData
    $consistency = Test-P0BootstrapSelfConsistent -Data $afterData
    $verdict = Get-P0BootstrapVerdict -Before $before -After $after -AfterSelfConsistent $consistency.Ok
    Write-Host "重绑后身份来源：$after"
    switch ($verdict.Verdict) {
        'passed'         { Write-Host '自举分支已被真机触达并通过：重绑前 event → 重绑后 bootstrap，且为 package 级无 activity。' -ForegroundColor Green; $exitCode = 0 }
        'not_reproduced' { Write-Host "场景未复现，判据未触达（不是通过）：$($verdict.Reason)" -ForegroundColor Yellow; $exitCode = 3 }
        'unavailable'    { Write-Host "无法判定：$($verdict.Reason)" -ForegroundColor Yellow; $exitCode = 4 }
        default {
            Write-Host "自举分支判失败：$($verdict.Reason)" -ForegroundColor Red
            if ($consistency.Issues.Count -gt 0) { Write-Host "  自洽性问题：$($consistency.Issues -join '；')" -ForegroundColor Red }
            $exitCode = 1
        }
    }
} catch {
    Write-Host "冷启动自举检查失败：$($_.Exception.Message)" -ForegroundColor Red
    $exitCode = 1
} finally {
    if ($null -ne $session) {
        $issues = @(try { Stop-P0DeviceProvision -Session $session } catch { @('device_provision_cleanup') })
        if ($issues.Count -gt 0) { Write-Host "清理问题：$($issues -join '；')" -ForegroundColor Yellow }
    }
}
exit $exitCode
