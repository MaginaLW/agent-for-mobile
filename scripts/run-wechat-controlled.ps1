#Requires -Version 7.5
<#
微信受控快捷工作流入口（严格独立于 scripts/run-daily-readonly.ps1）。

封装已实测闭环的微信文本发送（M0-2，默认 PA2553 横屏方案）与最新截图分享发送（M0-4）：
- 纵深防御：默认收件人为「文件传输助手」；发往非「文件传输助手」必须显式传入 -AllowNonSelfRecipient；
  且即便收件人是「文件传输助手」，网关侧仍强制经设备端 ConfirmOverlay 由现场真人拍板，绝无免确认白名单。
- 独占锁与零重试：非 DryRun 持 .checks/wechat-controlled.lock 独占锁，仅调用 1 次 scripts/dispatch.ps1，
  严禁自动重试、严禁调用 -Confirm / RESUME 恢复；无论成败在 finally 释放锁并删除临时渲染任务卡。
- 隐私脱敏：终端摘要与返回值绝不输出消息明文（仅显示 message_len=<N> 与 [REDACTED-LEN=<N>]），
  并脱敏 Bearer、32 位裸 hex 与本机绝对路径。

用法：
  scripts/run-wechat-controlled.ps1 -Action send-text -Message "你好，测试" -DryRun
  scripts/run-wechat-controlled.ps1 -Action send-text -Message "你好，测试" -Mode landscape
  scripts/run-wechat-controlled.ps1 -Action send-screenshot -Album "Screenshots" -DryRun
  scripts/run-wechat-controlled.ps1 -Action send-text -Recipient "同事甲" -AllowNonSelfRecipient -Message "会议提醒"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('send-text', 'send-screenshot')]
    [string]$Action,
    [string]$Recipient = '文件传输助手',
    [switch]$AllowNonSelfRecipient,
    [string]$Message = '',
    [ValidateSet('landscape', 'standard')]
    [string]$Mode = 'landscape',
    [string]$Album = '',
    [ValidateRange(1, 60)]
    [int]$TimeoutMin = 8,
    [string]$Model = '',
    [string]$Serial = '',
    [ValidateRange(0, 65535)][int]$LocalPort = 0,
    [string]$DispatchScriptPath = '',
    [string]$LedgerPath = '',
    [string]$LockPath = '',
    [switch]$DryRun
)

$SerialWasExplicit = $PSBoundParameters.ContainsKey('Serial')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)

. (Join-Path $PSScriptRoot 'lib\wechat-controlled-workflow.ps1')

$repoRoot = Split-Path $PSScriptRoot -Parent
$run = Invoke-WeChatControlledWorkflow `
    -RepoRoot $repoRoot `
    -Action $Action `
    -Recipient $Recipient `
    -AllowNonSelfRecipient:$AllowNonSelfRecipient `
    -Message $Message `
    -Mode $Mode `
    -Album $Album `
    -TimeoutMin $TimeoutMin `
    -Model $Model `
    -Serial $Serial `
    -HasExplicitSerial:$SerialWasExplicit `
    -LocalPort $LocalPort `
    -DispatchScriptPath $DispatchScriptPath `
    -LedgerPath $LedgerPath `
    -LockPath $LockPath `
    -DryRun:$DryRun

$headerTag = if ($run.dry_run) { '微信受控工作流（DryRun）' } else { '微信受控工作流结果' }
Write-Host ("[{0}] action={1} mode={2} recipient={3} outcome_class={4}" -f `
    $headerTag, $run.action, $run.mode, $run.recipient_summary, $run.outcome_class) -ForegroundColor Cyan

if ($run.action -ceq 'send-text') {
    Write-Host ("  payload: message_len={0} ({1})" -f $run.message_len, $run.message_redacted)
}
elseif (-not [string]::IsNullOrWhiteSpace($run.album_summary)) {
    Write-Host ("  payload: screenshot album={0}" -f $run.album_summary)
}
else {
    Write-Host '  payload: screenshot album=<latest>'
}

$durLabel = if ($null -ne $run.dur_s) { "$($run.dur_s)s" } else { '-' }
$turnsLabel = if ($null -ne $run.turns) { "$($run.turns)" } else { '-' }
Write-Host ("  dispatch: count={0} slug={1} result={2} dur={3} turns={4}" -f `
    $run.dispatch_count, $run.slug, $run.dispatch_result, $durLabel, $turnsLabel)

if (-not [string]::IsNullOrWhiteSpace($run.fail_reason)) {
    Write-Host ("  fail_reason: {0}" -f $run.fail_reason) -ForegroundColor Yellow
}
if (-not [string]::IsNullOrWhiteSpace($run.trace_file)) {
    Write-Host ("  trace: {0}" -f $run.trace_file)
}
if (-not [string]::IsNullOrWhiteSpace($run.note)) {
    Write-Host ("  note: {0}" -f $run.note)
}
if (-not [string]::IsNullOrWhiteSpace($run.observation)) {
    Write-Host ("  observation: {0}" -f $run.observation)
}

$guidanceColor = switch ($run.outcome_class) {
    'confirmed_and_verified' { 'Green'; break }
    'dry_run'                { 'Green'; break }
    'uncertain_timeout'      { 'Red'; break }
    'safety_terminal'        { 'Yellow'; break }
    default                  { 'Red' }
}
Write-Host ("  guidance: {0}" -f $run.user_guidance) -ForegroundColor $guidanceColor

if ($run.ok) { exit 0 } else { exit 1 }
