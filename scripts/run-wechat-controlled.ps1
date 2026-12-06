#Requires -Version 7.5
<#
微信受控快捷工作流入口（严格独立于只读编排器，独占锁、零重试、无明文回显）。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('send-text', 'send-screenshot')][string]$Action,
    [string]$Recipient = '文件传输助手',
    [switch]$AllowNonSelfRecipient,
    [string]$Message = '',
    [ValidateSet('landscape', 'standard')][string]$Mode = 'landscape',
    [string]$Album = '',
    [ValidateRange(1, 60)][int]$TimeoutMin = 8,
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

$run = Invoke-WeChatControlledWorkflow -RepoRoot (Split-Path $PSScriptRoot -Parent) -Action $Action -Recipient $Recipient `
    -AllowNonSelfRecipient:$AllowNonSelfRecipient -Message $Message -Mode $Mode -Album $Album -TimeoutMin $TimeoutMin `
    -Model $Model -Serial $Serial -HasExplicitSerial:$SerialWasExplicit -LocalPort $LocalPort `
    -DispatchScriptPath $DispatchScriptPath -LedgerPath $LedgerPath -LockPath $LockPath -DryRun:$DryRun

$hdr = if ($run.dry_run) { '微信受控工作流（DryRun）' } else { '微信受控工作流结果' }
Write-Host ("[{0}] action={1} mode={2} recipient={3} outcome_class={4}" -f $hdr, $run.action, $run.mode, $run.recipient_summary, $run.outcome_class) -ForegroundColor Cyan
if ($run.action -ceq 'send-text') { Write-Host ("  payload: message_len={0} ({1})" -f $run.message_len, $run.message_redacted) }
elseif ($run.album_summary) { Write-Host ("  payload: screenshot album={0}" -f $run.album_summary) }
else { Write-Host '  payload: screenshot album=<latest>' }
Write-Host ("  dispatch: count={0} slug={1} result={2} dur={3} turns={4}" -f $run.dispatch_count, $run.slug, $run.dispatch_result, $(if ($null -ne $run.dur_s) { "$($run.dur_s)s" } else { '-' }), $(if ($null -ne $run.turns) { "$($run.turns)" } else { '-' }))
if ($run.fail_reason) { Write-Host ("  fail_reason: {0}" -f $run.fail_reason) -ForegroundColor Yellow }
if ($run.trace_file) { Write-Host ("  trace: {0}" -f $run.trace_file) }
if ($run.note) { Write-Host ("  note: {0}" -f $run.note) }
if ($run.observation) { Write-Host ("  observation: {0}" -f $run.observation) }
$color = switch ($run.outcome_class) { 'confirmed_and_verified' { 'Green' } 'dry_run' { 'Green' } 'safety_terminal' { 'Yellow' } default { 'Red' } }
Write-Host ("  guidance: {0}" -f $run.user_guidance) -ForegroundColor $color
if ($run.ok) { exit 0 } else { exit 1 }
