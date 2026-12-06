#Requires -Version 7.5
# Self-contained API 36 testbench. Default only checks inputs (-PrepareOnly); -Run creates a fresh AVD.
# No default adb server, physical-device selection, approval injection, or overlay click is used.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SdkRoot,
    [Parameter(Mandatory)][string]$AvdManagerPath,
    [Parameter(Mandatory)][string]$JavaHome,
    [Parameter(Mandatory)][string]$ApkSignerPath,
    [Parameter(Mandatory)][string]$GatewayApk,
    [Parameter(Mandatory)][string]$TargetApk,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$ExpectedSourceSha,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$ExpectedGatewaySha256,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$ExpectedTargetSha256,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [ValidateRange(1024,65535)][int]$AdbServerPort = 5039,
    [ValidateRange(5554,5682)][int]$ConsolePort = 5580,
    [ValidateRange(1024,65535)][int]$HttpPort = 18848,
    [ValidateRange(60,900)][int]$BootTimeoutSeconds = 300,
    [ValidateRange(240,3600)][int]$RuntimeSeconds = 900,
    [switch]$PrepareOnly,
    [switch]$Run,
    [switch]$ImeProbe,
    [switch]$R5ObservationOnly,
    [switch]$HumanAllowProbe,
    [switch]$R5FailureProbe,
    [switch]$StaleAllowProbe
)
$ErrorActionPreference = 'Stop'; Set-StrictMode -Version 3.0
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$encoding = [Text.UTF8Encoding]::new($false, $true)
$imeProbeText = '台架中文输入甲乙'
$gatewayImeComponent = 'dev.magina.gateway/.ime.GatewayIme'
$gatewayImeIds = @($gatewayImeComponent, 'dev.magina.gateway/dev.magina.gateway.ime.GatewayIme')
$script:uuidPattern = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

function Assert-Bench([bool]$Condition, [string]$Reason) { if (-not $Condition) { throw $Reason } }
function Write-BenchJson([string]$Name, $Value) { [IO.File]::WriteAllText((Join-Path $script:output $Name), ($Value | ConvertTo-Json -Depth 60) + "`n", $encoding) }
function Set-BenchPhase([string]$Phase) {
    $script:phase = $Phase
    Write-BenchJson 'state.json' ([ordered]@{ phase = $Phase; elapsed_seconds = [int]$clock.Elapsed.TotalSeconds; serial = $summary.serial; server_pid = $summary.server_pid; emulator_pid = $summary.emulator_pid })
}
function Assert-BenchRemaining([int]$Reserve = 0) { Assert-Bench (($RuntimeSeconds - $clock.Elapsed.TotalSeconds) -gt $Reserve) 'runtime_budget_exhausted' }
function Assert-BenchLocalPath([string]$Path, [string]$Root) {
    $full = [IO.Path]::GetFullPath($Path); $prefix = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    Assert-Bench ($full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) 'path_outside_declared_root'
    for ($cur = $full; $cur.Length -ge $prefix.Length - 1; $cur = [IO.Path]::GetDirectoryName($cur)) {
        if (Test-Path -LiteralPath $cur) { Assert-Bench (-not ((Get-Item -LiteralPath $cur -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) 'path_reparse_point' }
    }
    return $full
}
function ConvertFrom-BenchJsonMap([string]$Raw, [int]$Count, [string]$JsonErr, [string]$SchemaErr) {
    try { $o = ConvertFrom-Json -InputObject $Raw -AsHashtable -Depth 10 -DateKind String } catch { throw $JsonErr }
    Assert-Bench ($o -is [Collections.IDictionary] -and $o.Count -eq $Count) $SchemaErr
    return $o
}
function Start-BenchProcess([string]$File, [string[]]$Arguments, [string]$InputText = '') {
    $s = [Diagnostics.ProcessStartInfo]::new()
    $s.FileName = $File; $s.WorkingDirectory = $repoRoot; $s.UseShellExecute = $false; $s.CreateNoWindow = $true
    $s.RedirectStandardOutput = $true; $s.RedirectStandardError = $true; $s.RedirectStandardInput = $true
    $s.StandardOutputEncoding = $encoding; $s.StandardErrorEncoding = $encoding
    if ([IO.Path]::GetExtension($File) -ieq '.bat') {
        foreach ($v in @($File) + $Arguments) { Assert-Bench ($v -notmatch '["&|<>^%!\r\n]') 'batch_argument_has_shell_metacharacter' }
        $s.FileName = Join-Path $env:SystemRoot 'System32/cmd.exe'
        $s.Arguments = '/d /s /c "' + ((@($File) + $Arguments | ForEach-Object { '"' + $_ + '"' }) -join ' ') + '"'
    } else { foreach ($a in $Arguments) { $s.ArgumentList.Add($a) } }
    foreach ($kv in $script:childEnvironment.GetEnumerator()) { $s.Environment[$kv.Key] = $kv.Value }
    $p = [Diagnostics.Process]::new(); $p.StartInfo = $s; Assert-Bench ($p.Start()) 'native_start_failed'
    if ($InputText) { $p.StandardInput.Write($InputText) }; $p.StandardInput.Close()
    return [pscustomobject]@{ Process = $p; Stdout = $p.StandardOutput.ReadToEndAsync(); Stderr = $p.StandardError.ReadToEndAsync() }
}
function Save-BenchProcess($Handle, [string]$Name, [switch]$Sensitive) {
    $out = $Handle.Stdout.GetAwaiter().GetResult(); $err = $Handle.Stderr.GetAwaiter().GetResult()
    if (-not $Sensitive) {
        [IO.File]::WriteAllText((Join-Path $script:output "$Name.stdout.txt"), $out, $encoding)
        [IO.File]::WriteAllText((Join-Path $script:output "$Name.stderr.txt"), $err, $encoding)
    }
    return [pscustomobject]@{ Output = $out; Error = $err; ExitCode = $Handle.Process.ExitCode }
}
function Invoke-BenchNative([string]$File, [string[]]$Arguments, [string]$Name, [int]$TimeoutSeconds = 30, [string]$InputText = '', [switch]$Sensitive, [int[]]$AllowedExitCodes = @(0)) {
    Assert-BenchRemaining; $script:commandIndex++; $log = '{0:d3}-{1}' -f $script:commandIndex, $Name
    $h = Start-BenchProcess $File $Arguments $InputText
    try {
        $to = [Math]::Min($TimeoutSeconds, [Math]::Max(1, [int]($RuntimeSeconds - $clock.Elapsed.TotalSeconds)))
        if (-not $h.Process.WaitForExit($to * 1000)) {
            $h.Process.Kill($true); $h.Process.WaitForExit(); [void](Save-BenchProcess $h $log -Sensitive:$Sensitive); throw "native_timeout_$Name"
        }
        $r = Save-BenchProcess $h $log -Sensitive:$Sensitive
        Assert-Bench ($r.ExitCode -in $AllowedExitCodes) "native_exit_$Name"
        return $r.Output.Trim()
    } finally { $h.Process.Dispose() }
}
function Get-BenchPortListeners([int[]]$Ports) {
    $f = 'State = 2 AND (' + ((@($Ports | ForEach-Object { "LocalPort = $_" })) -join ' OR ') + ')'
    try { return @(Get-CimInstance -Namespace 'root/StandardCimv2' -ClassName MSFT_NetTCPConnection -Filter $f -ErrorAction Stop) }
    catch { throw 'listener_ownership_probe_unavailable' }
}
function Assert-BenchOwnedServer {
    Assert-Bench ($null -ne $server -and -not $server.Process.HasExited) 'isolated_adb_server_exited'
    $ls = @(Get-BenchPortListeners @($AdbServerPort))
    Assert-Bench ($ls.Count -gt 0) 'isolated_adb_server_not_listening'
    Assert-Bench (@($ls | Where-Object { $_.OwningProcess -ne $server.Process.Id -or $_.LocalAddress -cnotin @('127.0.0.1','::1') }).Count -eq 0) 'isolated_adb_listener_owner_mismatch'
}
function Invoke-BenchAdb([string[]]$Arguments, [string]$Name, [int]$TimeoutSeconds = 30, [switch]$Sensitive) {
    Assert-BenchOwnedServer
    return Invoke-BenchNative $script:adb (@('-H','127.0.0.1','-P',"$AdbServerPort",'-s',$summary.serial) + $Arguments) $Name $TimeoutSeconds -Sensitive:$Sensitive
}
function Get-BenchPid([string]$Package, [string]$Name, [string]$ErrorCode) {
    $p = Invoke-BenchAdb @('shell','pidof',$Package) $Name; Assert-Bench ($p -cmatch '^[1-9][0-9]{0,8}$') $ErrorCode; return $p
}
function Get-BenchDeviceRows([string]$Devices) {
    $lines = @($Devices -split '[\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    Assert-Bench ($lines.Count -ge 1 -and $lines[0] -ceq 'List of devices attached' -and @($lines | Where-Object { $_ -ceq 'List of devices attached' }).Count -eq 1) 'adb_device_table_header_invalid'
    return @($lines | Select-Object -Skip 1)
}
function Get-BenchEmulatorArguments([string]$AvdName, [int]$Port, [bool]$Visible) {
    $args = [Collections.Generic.List[string]]::new()
    foreach ($a in @('-avd',$AvdName,'-ports',"$Port,$($Port + 1)")) { $args.Add($a) }
    if (-not $Visible) { $args.Add('-no-window') }
    foreach ($a in @('-no-audio','-no-boot-anim','-no-snapshot','-memory','2048','-gpu','software','-no-metrics')) { $args.Add($a) }
    return $args.ToArray()
}
function Invoke-BenchGatewayStartup {
    [void](Invoke-BenchAdb @('shell','am','start','-n','dev.magina.gateway/.MainActivity') 'initialize-owned-gateway')
    [void](Invoke-BenchAdb @('shell','run-as','dev.magina.gateway','am','start-foreground-service','--user','0','-n','dev.magina.gateway/.GatewayService') 'start-owned-gateway-service')
    [void](Invoke-BenchAdb @('forward','--no-rebind',"tcp:$HttpPort",'tcp:8848') 'owned-forward')
    $script:forwardAdded = $true; $script:client = [Net.Http.HttpClient]::new(); $script:client.Timeout = [Threading.Timeout]::InfiniteTimeSpan
    $script:mcpUri = [uri]"http://127.0.0.1:$HttpPort/mcp"; $healthy = $false
    foreach ($attempt in 1..15) {
        Assert-BenchRemaining 150
        try { if ((Invoke-WebRequest -Uri "http://127.0.0.1:$HttpPort/health" -TimeoutSec 2).Content.Trim() -ceq 'ok') { $healthy = $true; break } } catch {}
        Start-Sleep -Seconds 1
    }
    Assert-Bench $healthy 'gateway_http_not_ready'
    $prefs = Invoke-BenchAdb @('shell','run-as','dev.magina.gateway','cat','shared_prefs/gateway.xml') 'owned-credential-in-memory' 20 -Sensitive
    $tok = [string]([xml]$prefs).SelectSingleNode('/map/string[@name="token"]').InnerText; $prefs = $null
    Assert-Bench ($tok -cmatch '^[0-9a-f]{32}$') 'owned_gateway_credential_unavailable'; $script:token = $tok
}
function Invoke-BenchRpc([string]$Method, $Parameters, [string]$Name, [int]$TimeoutSeconds = 25) {
    Assert-BenchRemaining 10; $script:rpcId++
    $req = [ordered]@{ jsonrpc = '2.0'; id = $script:rpcId; method = $Method; params = $Parameters }
    Write-BenchJson "$Name.request.json" $req
    $msg = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, $script:mcpUri)
    $msg.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $script:token)
    $msg.Headers.Add('MCP-Protocol-Version', '2025-03-26')
    $msg.Content = [Net.Http.StringContent]::new(($req | ConvertTo-Json -Depth 40 -Compress), [Text.Encoding]::UTF8, 'application/json')
    $cts = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
    try {
        $resp = $script:client.SendAsync($msg, $cts.Token).GetAwaiter().GetResult()
        try {
            $raw = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            Assert-Bench $resp.IsSuccessStatusCode ("mcp_http_$([int]$resp.StatusCode)")
            [IO.File]::WriteAllText((Join-Path $script:output "$Name.response.json"), $raw, $encoding)
            $rpc = $raw | ConvertFrom-Json -Depth 100 -DateKind String
            Assert-Bench ($null -eq $rpc.PSObject.Properties['error'] -and $rpc.id -eq $script:rpcId) 'mcp_rpc_error_or_id_mismatch'
            return $rpc.result
        } finally { $resp.Dispose() }
    } finally { $cts.Dispose(); $msg.Dispose() }
}
function Invoke-BenchTool([string]$Tool, $Arguments, [string]$Name, [int]$TimeoutSeconds = 25) {
    $res = Invoke-BenchRpc 'tools/call' @{ name = $Tool; arguments = $Arguments } $Name $TimeoutSeconds
    $texts = @($res.content | Where-Object { $null -ne $_ -and $_.type -ceq 'text' })
    Assert-Bench ($texts.Count -eq 1) 'mcp_tool_envelope_ambiguous'
    $env = $texts[0].text | ConvertFrom-Json -Depth 100 -DateKind String
    Assert-Bench ($env.ok -is [bool] -and $env.audit_id -match '^a-[0-9]{6}$') 'gateway_envelope_invalid'
    $script:auditIds.Add($env.audit_id); return $env
}
function Assert-BenchToolOk($Envelope) {
    if ($Envelope.ok -ceq $true) { return }
    $code = 'unknown'
    if ($Envelope.PSObject.Properties['error'] -and $null -ne $Envelope.error -and $Envelope.error.PSObject.Properties['code'] -and
        $Envelope.error.code -is [string] -and $Envelope.error.code -cmatch '^E_[A-Z_]{1,80}$') { $code = $Envelope.error.code.ToLowerInvariant() }
    throw "tool_failed_$code"
}
function Assert-BenchForeground([string]$Name) {
    $fg = Invoke-BenchTool 'foreground_app' @{} $Name; Assert-BenchToolOk $fg
    Assert-Bench ($fg.ctx.app -ceq 'dev.magina.testtarget' -and $fg.ctx.foreground_known -eq $true) 'target_not_current_foreground'
}
function Get-BenchSnapshot([string]$Name) {
    Assert-BenchForeground "$Name-foreground"
    $snap = Invoke-BenchTool 'ui_snapshot' @{ scope = 'full' } $Name; Assert-BenchToolOk $snap
    $strict = ($HumanAllowProbe -or $StaleAllowProbe)
    if ($strict) { Assert-Bench ($snap.ctx.app -is [string]) 'human_allow_snapshot_foreground_unknown' }
    Assert-Bench ($snap.ctx.app -ceq 'dev.magina.testtarget') 'snapshot_foreground_changed'
    if ($strict) {
        Assert-Bench ($snap.ctx.foreground_known -is [bool] -and $snap.ctx.foreground_known) 'human_allow_snapshot_foreground_unknown'
        Assert-Bench ($snap.data.truncated -is [bool] -and -not $snap.data.truncated) 'human_allow_snapshot_truncated'
    }
    return $snap.data
}
function Find-BenchInput($Snapshot) {
    $m = @($Snapshot.elements | Where-Object { $_.role -ceq 'input' -and $_.source -ceq 'a11y' })
    Assert-Bench ($m.Count -eq 1) 'target_input_not_unique'; return $m[0]
}
function Get-BenchBooleanState($Snapshot, [string]$Prefix) {
    $m = @($Snapshot.elements | Where-Object { $_.source -ceq 'a11y' -and $_.text -cin @("${Prefix}true","${Prefix}false") })
    Assert-Bench ($m.Count -eq 1) 'target_boolean_state_not_unique'; return ($m[0].text -ceq "${Prefix}true")
}
function Get-BenchCount($Snapshot) {
    $strict = ($HumanAllowProbe -or $StaleAllowProbe)
    $m = @($Snapshot.elements | Where-Object { (-not $strict -or ($_.text -is [string] -and $_.source -is [string])) -and $_.text -cmatch '^本地发送回调次数：[0-9]+$' -and $_.source -ceq 'a11y' })
    Assert-Bench ($m.Count -eq 1) 'target_callback_count_unavailable'; return [int]($m[0].text -replace '^本地发送回调次数：', '')
}
function Get-BenchSendButtonRef($Snapshot, [string]$ButtonErr, [string]$RefErr = $ButtonErr) {
    $b = @($Snapshot.elements | Where-Object { $_.text -is [string] -and $_.text -ceq '发送（仅本地计数）' -and $_.role -is [string] -and $_.role -ceq 'button' -and $_.source -is [string] -and $_.source -ceq 'a11y' })
    Assert-Bench ($b.Count -eq 1) $ButtonErr
    Assert-Bench ($b[0].ref -is [string] -and -not [string]::IsNullOrWhiteSpace($b[0].ref)) $RefErr; return $b[0].ref
}
function Open-BenchRoute([string]$Route) {
    $opened = Invoke-BenchTool 'intent_send' @{ action = 'android.intent.action.VIEW'; uri = "agent-testbench://target/$Route"; package = 'dev.magina.testtarget' } "route-$Route"
    Assert-BenchToolOk $opened; Assert-BenchForeground "route-$Route-foreground"
    $summary.routes_verified += ,$Route; if ($R5ObservationOnly) { $script:r5Routes[$Route] = $opened }; return $opened
}
function Wait-BenchHumanReady {
    $ready = Join-Path $script:output 'human-ready'; $cancel = Join-Path $script:output 'human-cancel'
    Set-BenchPhase 'await_human_ready'
    Write-Host $(if (-not $HumanAllowProbe -and $StaleAllowProbe) {
        '等待本轮获准的 assistant_computer_use 盯住自有 AVD 窗口；ready 只安排显示卡，真正允许仍须实际 Android 确认卡。'
    } else { '请现场用户盯住模拟器窗口，再记录本轮就绪或取消；就绪只安排显示卡，不是允许危险动作。' })
    while ($true) {
        Assert-BenchRemaining 150
        foreach ($sig in @($cancel, $ready)) {
            if (Test-Path -LiteralPath $sig) {
                Assert-Bench (Test-Path -LiteralPath $sig -PathType Leaf) 'human_ready_signal_not_leaf'
                Assert-Bench (-not ((Get-Item -LiteralPath $sig -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) 'human_ready_signal_reparse_point'
                if ($sig -ceq $cancel) { throw 'human_ready_cancelled' }
                Set-BenchPhase 'human_ready_received'; return
            }
        }
        Start-Sleep -Milliseconds 250
    }
}

# ---------- 严格审计与子模式执行 ----------

function Assert-BenchActionAudit($Audit, $Response, [string]$Ref, [string]$ExpectedResult, [string]$ExpectedChannel, [string]$Prefix) {
    Assert-Bench ($Response.audit_id -is [string] -and $Response.audit_id -cmatch '^a-[0-9]{6}$') $(if ($Prefix -ceq 'human_allow') { 'human_allow_response_audit_id_invalid' } else { 'stale_audit_id_invalid' })
    $entries = @($Audit | Where-Object { $null -ne $_ -and $_.id -ceq $Response.audit_id })
    Assert-Bench ($entries.Count -eq 1) "${Prefix}_audit_missing_or_duplicate"
    $e = $entries[0]
    Assert-Bench ($e.id -is [string] -and $e.tool -is [string] -and $e.tool -ceq 'ui_action' -and
        $e.result -is [string] -and $e.result -ceq $ExpectedResult -and $e.channel -is [string] -and $e.channel -ceq $ExpectedChannel -and
        $e.args -is [pscustomobject] -and $e.args.action -is [string] -and $e.args.action -ceq 'click' -and $e.args.ref -is [string] -and $e.args.ref -ceq $Ref) "${Prefix}_audit_call_mismatch"
    Assert-Bench (@($Audit | Where-Object { $null -ne $_ -and $_.tool -ceq 'ui_action' }).Count -eq 1) $(if ($Prefix -ceq 'human_allow') { 'human_allow_extra_action_audit' } else { 'stale_audit_call_mismatch' })
    Assert-Bench ($e.note -is [string]) "${Prefix}_audit_note_invalid"
    $toks = @($e.note -split ';')
    $dec = @($toks | Where-Object { $_.StartsWith('confirmation=', [StringComparison]::Ordinal) })
    $ch = @($toks | Where-Object { $_.StartsWith('decided_via=', [StringComparison]::Ordinal) })
    $ctx = @($toks | Where-Object { $_.StartsWith('context=', [StringComparison]::Ordinal) })
    $reqOk = if ($Prefix -ceq 'human_allow') {
        $dec.Count -eq 2 -and @($dec | Where-Object { $_ -ceq 'confirmation=requested' }).Count -eq 1 -and @($dec | Where-Object { $_ -ceq 'confirmation=allowed' }).Count -eq 1
    } else {
        @($dec | Where-Object { $_ -ceq 'confirmation=allowed' }).Count -eq 1 -and @($dec | Where-Object { $_ -cnotin @('confirmation=requested','confirmation=allowed') }).Count -eq 0
    }
    Assert-Bench ($reqOk -and $ch.Count -eq 1 -and $ch[0] -ceq 'decided_via=overlay' -and $ctx.Count -ge 1 -and @($ctx | Where-Object { $_ -cne 'context=rechecked' }).Count -eq 0) $(if ($Prefix -ceq 'human_allow') { 'human_allow_decision_not_proven' } else { 'stale_audit_decision_not_proven' })
}
function Read-BenchIntentObservation($Entry, [string]$AuditId, [int]$ProcessId, [string]$Poll, [long]$MinTime = 0L, [switch]$R5Mode) {
    $mk = ';r5_observation='
    $e = if ($R5Mode) { @{ m='r5_note_missing_or_duplicate'; j='r5_note_invalid_json'; s='r5_note_invalid_schema'; i='r5_note_identity_unverified'; l='r5_note_not_positive_landing'; t='r5_note_time_order_invalid' } }
         else { @{ m='intent_observation_missing_or_duplicate'; j='intent_observation_invalid_json'; s='intent_observation_invalid'; i='intent_observation_invalid'; l='intent_observation_invalid'; t='intent_observation_time_invalid' } }
    Assert-Bench ($Entry.note -is [string] -and [regex]::Matches($Entry.note, [regex]::Escape($mk)).Count -eq 1) $e.m
    $o = ConvertFrom-BenchJsonMap $Entry.note.Substring($Entry.note.IndexOf($mk) + $mk.Length) 12 $e.j $e.s
    Assert-Bench ($o['v'] -is [long] -and $o['v'] -eq 1 -and $o['available'] -is [bool] -and $o['available'] -and
        $o['audit_id'] -is [string] -and $o['audit_id'] -ceq $AuditId -and $o['pid'] -is [long] -and $o['pid'] -eq $ProcessId -and
        $o['process_instance'] -is [string] -and $o['process_instance'] -cmatch $script:uuidPattern) $e.i
    Assert-Bench ($o['dispatch'] -is [string] -and $o['dispatch'] -ceq 'returned' -and $o['poll'] -is [string] -and $o['poll'] -ceq $Poll -and $o['checks'] -is [long] -and $o['checks'] -gt 0) $e.l
    $last = $MinTime
    foreach ($k in @('dispatch_entered_ms','dispatch_returned_ms','poll_start_ms','poll_end_ms')) {
        Assert-Bench ($o[$k] -is [long] -and $o[$k] -ge 0 -and $o[$k] -ge $last) $e.t; $last = $o[$k]
    }
    return $o
}
function Assert-BenchIntentAudit($Audit, [string]$AuditId, [string]$Uri, [string]$ExpectedResult, [switch]$SingleIntent, [string]$IdErr, [string]$MissingErr, [string]$MismatchErr) {
    Assert-Bench ($AuditId -is [string] -and $AuditId -cmatch '^a-[0-9]{6}$') $IdErr
    $entries = @($Audit | Where-Object { $null -ne $_ -and $_.id -ceq $AuditId })
    Assert-Bench ($entries.Count -eq 1) $MissingErr; $e = $entries[0]
    Assert-Bench ($e.id -is [string] -and $e.tool -is [string] -and $e.tool -ceq 'intent_send' -and
        $e.result -is [string] -and $e.result -ceq $ExpectedResult -and $e.channel -is [string] -and $e.channel -ceq 'intent' -and
        $e.args -is [pscustomobject] -and $e.args.action -is [string] -and $e.args.action -ceq 'android.intent.action.VIEW' -and
        $e.args.package -is [string] -and $e.args.package -ceq 'dev.magina.testtarget' -and $e.args.uri -is [string] -and $e.args.uri -ceq $Uri -and
        $null -eq $e.args.PSObject.Properties['component'] -and (-not $SingleIntent -or @($Audit | Where-Object { $null -ne $_ -and $_.tool -ceq 'intent_send' }).Count -eq 1)) $MismatchErr
    return $e
}
function Invoke-BenchHumanAllow {
    [void](Open-BenchRoute 'conversation')
    $before = Get-BenchSnapshot 'human-allow-before'; $summary.callback_count_before = Get-BenchCount $before
    Assert-Bench ($summary.callback_count_before -eq 0) 'human_allow_counter_not_zero_before'
    $ref = Get-BenchSendButtonRef $before 'human_allow_button_not_unique' 'human_allow_button_ref_missing'
    Assert-BenchRemaining 120; Set-BenchPhase 'await_human_allow'
    Write-Host '请现场用户仅在模拟器内实际可见的 Android 确认卡核对并点击允许；PC 答复不构成决定，Agent 不得点击确认。'
    $allowed = Invoke-BenchTool 'ui_action' @{ ref = $ref; action = 'click' } 'human-allowed-click' 100
    Assert-BenchToolOk $allowed
    Assert-Bench ($allowed.ok -is [bool] -and $allowed.ok -and $allowed.data.done -is [bool] -and $allowed.data.done -and
        $allowed.ctx.app -is [string] -and $allowed.ctx.app -ceq 'dev.magina.testtarget' -and $allowed.ctx.foreground_known -is [bool] -and $allowed.ctx.foreground_known) 'human_allow_response_invalid'
    $summary.confirmation_result = 'allowed_pending_audit'
    $summary.callback_count_after = Get-BenchCount (Get-BenchSnapshot 'human-allow-after')
    Assert-Bench ($summary.callback_count_after -eq 1) 'human_allow_callback_count_not_one'
    return @{ Response = $allowed; Ref = $ref }
}
function Assert-BenchHumanAllowAudit($Audit, $Invocation) { Assert-BenchActionAudit $Audit $Invocation.Response $Invocation.Ref 'OK' 'a11y' 'human_allow' }
function Read-BenchR5Receipts([string]$Name) {
    $cmd = "'if [ ! -e files ]; then printf R5_RECEIPTS_ABSENT; elif [ ! -d files ] || [ ! -x files ]; then exit 1; elif [ ! -e files/r5-finish-receipts.jsonl ]; then printf R5_RECEIPTS_ABSENT; else cat files/r5-finish-receipts.jsonl; fi'"
    $raw = Invoke-BenchAdb @('shell','run-as','dev.magina.testtarget','sh','-c',$cmd) $Name
    [string[]]$lines = @()
    if ($raw -cne 'R5_RECEIPTS_ABSENT') { $lines = @($raw -split '\r?\n' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
    $rows = [Collections.Generic.List[object]]::new()
    foreach ($line in $lines) {
        $r = ConvertFrom-BenchJsonMap $line 9 'r5_local_receipt_invalid_json' 'r5_local_receipt_invalid'
        Assert-Bench ($r['schema'] -is [long] -and $r['schema'] -eq 1 -and $r['source'] -is [string] -and $r['source'] -ceq 'test_target_onCreate' -and
            $r['scenario'] -is [string] -and $r['scenario'] -ceq 'r5_no_display_finish' -and $r['nonce'] -is [string] -and $r['nonce'] -cmatch '^r5-[0-9a-f]{32}$' -and
            $r['package'] -is [string] -and $r['package'] -ceq 'dev.magina.testtarget' -and $r['component'] -is [string] -and $r['component'] -ceq 'dev.magina.testtarget.R5NoDisplayActivity' -and
            $r['pid'] -is [long] -and $r['pid'] -gt 0 -and $r['process_start_elapsed_realtime_ms'] -is [long] -and $r['process_start_elapsed_realtime_ms'] -ge 0 -and
            $r['received_elapsed_realtime_ms'] -is [long] -and $r['received_elapsed_realtime_ms'] -ge $r['process_start_elapsed_realtime_ms']) 'r5_local_receipt_invalid'
        $rows.Add($r)
    }
    return @{ Lines = $lines; Rows = $rows.ToArray() }
}
function Invoke-BenchR5Failure {
    $fg = Invoke-BenchTool 'foreground_app' @{} 'r5-failure-baseline-foreground'; Assert-BenchToolOk $fg
    Assert-Bench ($fg.ctx.app -is [string] -and $fg.ctx.app -ceq 'dev.magina.gateway' -and $fg.ctx.foreground_known -is [bool] -and $fg.ctx.foreground_known) 'r5_failure_baseline_not_gateway'
    $pidBefore = Get-BenchPid 'dev.magina.gateway' 'r5-failure-process-before' 'r5_failure_process_invalid'
    $before = Read-BenchR5Receipts 'r5-receipts-before'
    $nonce = 'r5-' + [guid]::NewGuid().ToString('N'); Assert-Bench (@($before.Rows | Where-Object { $_['nonce'] -ceq $nonce }).Count -eq 0) 'r5_failure_nonce_preexists'
    $uri = "agent-testbench://r5/finish?nonce=$nonce"; Assert-BenchRemaining 120; Set-BenchPhase 'single_r5_failure_dispatch'
    $resp = Invoke-BenchTool 'intent_send' @{ action = 'android.intent.action.VIEW'; uri = $uri; package = 'dev.magina.testtarget' } 'r5-failure-intent' 25
    Assert-Bench ($resp.ok -is [bool] -and -not $resp.ok -and $resp.error -is [pscustomobject] -and $resp.error.code -is [string] -and $resp.error.code -ceq 'E_VERIFY_FAIL' -and
        $resp.error.channel -is [string] -and $resp.error.channel -ceq 'intent' -and $resp.error.retryable -is [bool] -and -not $resp.error.retryable -and $null -eq $resp.PSObject.Properties['data']) 'r5_failure_expected_error_not_observed'
    $after = Read-BenchR5Receipts 'r5-receipts-after'
    Assert-Bench ((Invoke-BenchAdb @('shell','pidof','dev.magina.gateway') 'r5-failure-process-after') -ceq $pidBefore) 'r5_failure_process_changed'
    Assert-Bench ($after.Lines.Count -eq ($before.Lines.Count + 1)) 'r5_failure_receipt_increment_not_one'
    for ($i = 0; $i -lt $before.Lines.Count; $i++) { Assert-Bench ($after.Lines[$i] -ceq $before.Lines[$i]) 'r5_failure_receipt_history_changed' }
    $rec = @($after.Rows | Where-Object { $_['nonce'] -ceq $nonce })
    Assert-Bench ($rec.Count -eq 1 -and $after.Rows[-1]['nonce'] -ceq $nonce) 'r5_failure_receipt_nonce_mismatch'
    return @{ Response = $resp; Uri = $uri; Receipt = $rec[0]; GatewayPid = [int]$pidBefore }
}
function Assert-BenchR5FailureAudit($Audit, $Invocation) {
    $e = Assert-BenchIntentAudit $Audit $Invocation.Response.audit_id $Invocation.Uri 'E_VERIFY_FAIL' -SingleIntent -IdErr 'r5_failure_audit_id_invalid' -MissingErr 'r5_failure_audit_missing_or_duplicate' -MismatchErr 'r5_failure_audit_call_mismatch'
    $o = Read-BenchIntentObservation $e $Invocation.Response.audit_id $Invocation.GatewayPid 'timeout'
    Assert-Bench ($Invocation.Receipt['received_elapsed_realtime_ms'] -ge $o['dispatch_entered_ms'] -and $Invocation.Receipt['received_elapsed_realtime_ms'] -le $o['poll_end_ms']) 'r5_failure_receipt_outside_call'
}
function Read-BenchStaleCounter([string]$Name) {
    $r = ConvertFrom-BenchJsonMap (Invoke-BenchAdb @('shell','run-as','dev.magina.testtarget','cat','files/stale-callback-state.json') $Name) 6 'stale_counter_invalid_json' 'stale_counter_invalid_or_nonzero'
    Assert-Bench ($r['schema'] -is [long] -and $r['schema'] -eq 1 -and $r['process_id'] -is [long] -and $r['process_id'] -gt 0 -and
        $r['activity_instance'] -is [string] -and $r['activity_instance'] -cmatch $script:uuidPattern -and $r['page_generation'] -is [long] -and $r['page_generation'] -gt 0 -and
        $r['page_generated_elapsed_realtime_ms'] -is [long] -and $r['page_generated_elapsed_realtime_ms'] -ge 0 -and $r['callback_count'] -is [long] -and $r['callback_count'] -eq 0) 'stale_counter_invalid_or_nonzero'
    return $r
}
function Invoke-BenchStaleAllow {
    $gwPid = Get-BenchPid 'dev.magina.gateway' 'stale-gateway-process-before' 'stale_gateway_process_invalid'
    $route = Open-BenchRoute 'stale-conversation'
    $before = Get-BenchSnapshot 'stale-before'; $summary.callback_count_before = Get-BenchCount $before
    Assert-Bench ($summary.callback_count_before -eq 0) 'stale_counter_not_zero_before'
    $ref = Get-BenchSendButtonRef $before 'stale_button_not_unique'
    $counter = Read-BenchStaleCounter 'stale-counter-before'
    $tPid = Invoke-BenchAdb @('shell','pidof','dev.magina.testtarget') 'stale-target-process-before'
    Assert-Bench ($tPid -cmatch '^[1-9][0-9]{0,8}$' -and [long]$tPid -eq $counter['process_id']) 'stale_target_process_invalid'
    $sec = Invoke-BenchAdb @('shell','date','+%s') 'stale-device-clock'; Assert-Bench ($sec -cmatch '^[1-9][0-9]{8,10}$') 'stale_device_clock_invalid'
    $now = [long]$sec * 1000; $nonce = 'stale-' + [guid]::NewGuid().ToString('N')
    $ctrl = [ordered]@{ run_id = $nonce; leg = 'stale'; nonce = $nonce; expires_at_ms = ($now + 180000); tool = 'ui_action'; action = 'click'; initial_package = 'dev.magina.testtarget'; stale_after_allow = $true }
    Write-BenchJson 'stale-control.json' $ctrl; $rem = "/data/local/tmp/$nonce.json"
    foreach ($s in @(
        @(@('push',(Join-Path $script:output 'stale-control.json'),$rem), 'stale-control-upload'),
        @(@('shell','run-as','dev.magina.gateway','cp',$rem,'files/test-control.json'), 'stale-control-install'),
        @(@('shell','run-as','dev.magina.gateway','chmod','600','files/test-control.json'), 'stale-control-mode'),
        @(@('shell','rm','-f',$rem), 'stale-control-temp-remove')
    )) { [void](Invoke-BenchAdb $s[0] $s[1]) }
    Assert-BenchRemaining 120; Set-BenchPhase 'await_stale_allow'
    Write-Host '本轮 actor=assistant_computer_use；仅在真实 AVD 确认卡允许一次，随后 debug HOME 应触发原安全门 stale 拒绝，不重发。'
    $resp = Invoke-BenchTool 'ui_action' @{ ref = $ref; action = 'click' } 'stale-allowed-click' 100
    Assert-Bench ($resp.ok -is [bool] -and -not $resp.ok -and $resp.error -is [pscustomobject] -and $resp.error.code -is [string] -and $resp.error.code -ceq 'E_STALE_REF' -and
        $resp.error.channel -is [string] -and $resp.error.channel -ceq 'safety' -and $resp.error.retryable -is [bool] -and -not $resp.error.retryable) 'stale_expected_error_not_observed'
    $st = ConvertFrom-BenchJsonMap (Invoke-BenchAdb @('shell','run-as','dev.magina.gateway','cat','files/test-confirmation-state.json') 'stale-confirm-state') 13 'stale_confirmation_invalid_json' 'stale_confirmation_binding_invalid'
    Assert-Bench ($st['run_id'] -is [string] -and $st['run_id'] -ceq $nonce -and $st['nonce'] -is [string] -and $st['nonce'] -ceq $nonce -and
        $st['leg'] -is [string] -and $st['leg'] -ceq 'stale' -and $st['tool'] -is [string] -and $st['tool'] -ceq 'ui_action' -and
        $st['action'] -is [string] -and $st['action'] -ceq 'click' -and $st['initial_package'] -is [string] -and $st['initial_package'] -ceq 'dev.magina.testtarget' -and
        $st['state'] -is [string] -and $st['state'] -ceq 'allowed' -and $st['decided_via'] -is [string] -and $st['decided_via'] -ceq 'overlay' -and
        $st['confirm_id'] -is [string] -and $st['confirm_id'] -cmatch '^[0-9a-f]{12}$' -and $st['evidence_file'] -is [string] -and $st['evidence_file'] -ceq "confirmation-$($st['confirm_id']).png" -and
        $st['card_visible'] -is [bool] -and $st['card_visible'] -and $st['capture_attempts'] -is [long] -and $st['capture_attempts'] -gt 0 -and $st['time'] -is [string]) 'stale_confirmation_binding_invalid'
    $decAt = [DateTimeOffset]::MinValue
    Assert-Bench ([DateTimeOffset]::TryParse($st['time'], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$decAt) -and $decAt.ToUnixTimeMilliseconds() -ge $now -and $decAt.ToUnixTimeMilliseconds() -lt $ctrl.expires_at_ms) 'stale_confirmation_time_invalid'
    $after = Read-BenchStaleCounter 'stale-counter-after'
    foreach ($k in @('process_id','activity_instance','page_generation','page_generated_elapsed_realtime_ms')) { Assert-Bench ($after[$k] -ceq $counter[$k]) 'stale_target_instance_changed' }
    Assert-Bench ((Invoke-BenchAdb @('shell','pidof','dev.magina.testtarget') 'stale-target-process-after') -ceq $tPid -and (Invoke-BenchAdb @('shell','pidof','dev.magina.gateway') 'stale-gateway-process-after') -ceq $gwPid) 'stale_process_changed'
    $summary.callback_count_after = 0; return @{ Response = $resp; Ref = $ref; State = $st; Route = $route; GatewayPid = [int]$gwPid; Counter = $counter }
}
function Assert-BenchStaleAudit($Audit, $Invocation) {
    Assert-BenchActionAudit $Audit $Invocation.Response $Invocation.Ref 'E_STALE_REF' 'safety' 'stale'
    $re = Assert-BenchIntentAudit $Audit $Invocation.Route.audit_id 'agent-testbench://target/stale-conversation' 'OK' -SingleIntent -IdErr 'stale_route_audit_invalid' -MissingErr 'stale_route_audit_invalid' -MismatchErr 'stale_route_audit_invalid'
    $o = Read-BenchIntentObservation $re $Invocation.Route.audit_id $Invocation.GatewayPid 'hit'
    Assert-Bench ($Invocation.Counter['page_generated_elapsed_realtime_ms'] -ge $o['dispatch_entered_ms'] -and $Invocation.Counter['page_generated_elapsed_realtime_ms'] -le $o['poll_end_ms']) 'stale_counter_outside_route'
}
function Assert-BenchR5Observations($Audit, $Routes, [int]$ProcessId) {
    Assert-Bench ($ProcessId -gt 0 -and $Routes.Count -eq 3) 'r5_route_or_process_missing'
    $inst = $null; $prevEnd = -1L; $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($route in @('list','search','conversation')) {
        $resp = $Routes[$route]
        Assert-Bench ($null -ne $resp -and $resp.ok -is [bool] -and $resp.ok -and $resp.data.sent -is [bool] -and $resp.data.sent -and $resp.data.target_package -ceq 'dev.magina.testtarget' -and
            $resp.data.foreground_verified -is [bool] -and $resp.data.foreground_verified -and $resp.data.verification_status -ceq 'verified' -and $resp.data.verification_scope -ceq 'package') 'r5_route_response_unverified'
        Assert-Bench ($resp.audit_id -cmatch '^a-[0-9]{6}$' -and $ids.Add($resp.audit_id)) 'r5_route_audit_id_invalid'
        $e = Assert-BenchIntentAudit $Audit $resp.audit_id "agent-testbench://target/$route" 'OK' -IdErr 'r5_route_audit_id_invalid' -MissingErr 'r5_audit_missing_or_duplicate' -MismatchErr 'r5_audit_route_mismatch'
        $o = Read-BenchIntentObservation $e $resp.audit_id $ProcessId 'hit' -MinTime ([Math]::Max(0L, $prevEnd)) -R5Mode
        if ($null -eq $inst) { $inst = $o['process_instance'] }; Assert-Bench ($o['process_instance'] -ceq $inst) 'r5_process_instance_changed'; $prevEnd = $o['poll_end_ms']
    }
}
function Restore-BenchIme {
    Assert-Bench ($null -ne $script:imeState -and $script:emulatorVerified) 'ime_restore_original_state_unavailable'
    $script:imeRestoreAttempted = $true; $summary.ime_restore_attempted = $true; $summary.ime_restore_verified = $false; Set-BenchPhase 'restore_original_avd_ime'
    if ($script:imeState.Changed) {
        [void](Invoke-BenchAdb @('shell','ime','set','--user','0',$script:imeState.Default) 'restore-original-ime' 20)
        [void](Invoke-BenchAdb @('shell','settings','--user','0','put','secure','enabled_input_methods',"'$($script:imeState.Enabled)'") 'restore-original-enabled-imes' 20)
    }
    $rd = Invoke-BenchAdb @('shell','settings','--user','0','get','secure','default_input_method') 'read-restored-default-ime' 15
    $re = Invoke-BenchAdb @('shell','settings','--user','0','get','secure','enabled_input_methods') 'read-restored-enabled-imes' 15
    Assert-Bench ($rd -ceq $script:imeState.Default -and $re -ceq $script:imeState.Enabled) 'original_ime_restore_readback_mismatch'
    $summary.ime_restore_verified = $true; $summary.ime_restore_reason = 'original_default_and_enabled_state_match'
}
function Invoke-BenchModeRun {
    if ($HumanAllowProbe -or $StaleAllowProbe) { Wait-BenchHumanReady }
    if ($R5ObservationOnly) {
        $pBefore = Get-BenchPid 'dev.magina.gateway' 'r5-process-before' 'r5_process_identity_ambiguous'
        foreach ($r in @('list','search','conversation')) { [void](Open-BenchRoute $r) }
        Assert-Bench ((Invoke-BenchAdb @('shell','pidof','dev.magina.gateway') 'r5-process-after') -ceq $pBefore) 'r5_process_identity_changed'
        return @{ ProcessId = [int]$pBefore }
    }
    if ($HumanAllowProbe) { return (Invoke-BenchHumanAllow) }
    if ($R5FailureProbe)  { return (Invoke-BenchR5Failure) }
    if ($StaleAllowProbe) { return (Invoke-BenchStaleAllow) }

    [void](Open-BenchRoute 'list'); [void](Get-BenchSnapshot 'list-snapshot'); [void](Open-BenchRoute 'search')
    $snap = Get-BenchSnapshot 'search-before-focus'
    $summary.input_focus_before = Get-BenchBooleanState $snap '输入框焦点：'; $summary.touch_exploration_enabled = Get-BenchBooleanState $snap '触摸探索：'
    Assert-Bench ($summary.input_focus_before -ceq $false) 'target_search_input_not_initially_unfocused'
    Assert-Bench ($summary.touch_exploration_enabled -ceq $false) 'unexpected_touch_exploration_mode'
    $focused = Invoke-BenchTool 'ui_action' @{ ref = (Find-BenchInput $snap).ref; action = 'focus' } 'focus-search'
    Assert-Bench (-not $focused.ok -and $focused.error.code -ceq 'E_VERIFY_FAIL' -and $focused.error.channel -ceq 'a11y') 'unexpected_accessibility_focus_result'
    $summary.accessibility_focus_result = $focused.error.code; $summary.accessibility_focus_negative_verified = $true
    $snap = Get-BenchSnapshot 'search-before-set-text'; $summary.input_focus_after_focus_probe = Get-BenchBooleanState $snap '输入框焦点：'
    Assert-Bench ($summary.input_focus_after_focus_probe -ceq $false) 'accessibility_probe_changed_input_focus'
    $typed = Invoke-BenchTool 'ui_action' @{ ref = (Find-BenchInput $snap).ref; action = 'set_text'; text = 'TESTBENCH_SEARCH' } 'set-search-text'
    Assert-BenchToolOk $typed; Assert-Bench ((Find-BenchInput (Get-BenchSnapshot 'search-readback')).text -ceq 'TESTBENCH_SEARCH') 'set_text_readback_mismatch'
    $summary.ordinary_actions_verified += ,'set_text_readback'

    [void](Open-BenchRoute 'conversation')
    $before = Get-BenchSnapshot 'conversation-before-confirmation'; $summary.callback_count_before = Get-BenchCount $before
    Assert-Bench ($summary.callback_count_before -eq 0) 'callback_not_zero_before_confirmation'
    $btnRef = Get-BenchSendButtonRef $before 'send_counter_button_not_unique'
    Assert-BenchRemaining 120; Set-BenchPhase 'await_real_confirmation_timeout_no_injection'
    $denied = Invoke-BenchTool 'ui_action' @{ ref = $btnRef; action = 'click' } 'unconfirmed-click' 100
    Assert-Bench (-not $denied.ok -and $denied.error.code -ceq 'E_CONFIRM_TIMEOUT') 'unexpected_confirmation_terminal'
    $summary.confirmation_result = $denied.error.code; $summary.callback_count_after = Get-BenchCount (Get-BenchSnapshot 'conversation-after-timeout')
    Assert-Bench ($summary.callback_count_after -eq 0) 'unconfirmed_click_executed'

    $imeTyped = $null
    if ($ImeProbe) {
        Assert-BenchRemaining 150; Set-BenchPhase 'prepare_owned_avd_ime_probe'; $summary.ime_probe_started = $true; $summary.ime_probe_status = 'running'
        $origDef = Invoke-BenchAdb @('shell','settings','--user','0','get','secure','default_input_method') 'save-original-default-ime' 15
        $origEn = Invoke-BenchAdb @('shell','settings','--user','0','get','secure','enabled_input_methods') 'save-original-enabled-imes' 15
        Assert-Bench ($origDef -cmatch '^[A-Za-z][A-Za-z0-9_.]*/[A-Za-z.][A-Za-z0-9_.]*$' -and $origEn -cne 'null' -and $origEn -cmatch '^[A-Za-z0-9_./:;-]+$') 'original_ime_state_unknown_or_invalid'
        $script:imeState = [pscustomobject]@{ Default = $origDef; Enabled = $origEn; Changed = $false }; $summary.ime_original_default = $origDef; $summary.ime_original_enabled = $origEn
        if (@($origEn -split ':' | ForEach-Object { ($_ -split ';')[0] } | Where-Object { $_ -cin $gatewayImeIds }).Count -eq 0) { $script:imeState.Changed = $true; [void](Invoke-BenchAdb @('shell','ime','enable','--user','0',$gatewayImeComponent) 'enable-owned-gateway-ime' 20) }
        if ($origDef -cnotin $gatewayImeIds) { $script:imeState.Changed = $true; [void](Invoke-BenchAdb @('shell','ime','set','--user','0',$gatewayImeComponent) 'select-owned-gateway-ime' 20) }
        $selDef = Invoke-BenchAdb @('shell','settings','--user','0','get','secure','default_input_method') 'read-selected-default-ime' 15
        $selEn = Invoke-BenchAdb @('shell','settings','--user','0','get','secure','enabled_input_methods') 'read-selected-enabled-imes' 15
        $summary.ime_selected_default = $selDef
        Assert-Bench ($selDef -cin $gatewayImeIds -and @($selEn -split ':' | ForEach-Object { ($_ -split ';')[0] } | Where-Object { $_ -cin $gatewayImeIds }).Count -eq 1) 'gateway_ime_selection_not_verified'
        [void](Open-BenchRoute 'ime-only')
        $imeFg = Invoke-BenchTool 'foreground_app' @{} 'ime-session-ready'; Assert-BenchToolOk $imeFg
        Assert-Bench ($imeFg.ctx.app -ceq 'dev.magina.testtarget' -and $imeFg.ctx.foreground_known -eq $true -and $imeFg.ctx.caps -ccontains 'ime_active') 'ime_probe_target_or_input_session_not_ready'
        $imeBefore = Get-BenchSnapshot 'ime-only-before-input'; [void](Find-BenchInput $imeBefore)
        Assert-Bench ($imeBefore.focused_identity_source -ceq 'a11y' -and -not [string]::IsNullOrWhiteSpace([string]$imeBefore.focused_input_id)) 'ime_probe_focused_editable_unavailable'
        Assert-Bench (@($imeBefore.elements | Where-Object { $_.source -ceq 'a11y' -and $_.text -ceq '无障碍 SET_TEXT 拒绝次数：0' }).Count -eq 1) 'ime_probe_set_text_rejection_baseline_invalid'
        Set-BenchPhase 'type_text_through_real_ime'
        $imeTyped = Invoke-BenchTool 'type_text' @{ text = $imeProbeText; mode = 'replace' } 'ime-type-text' 30
        Assert-BenchToolOk $imeTyped; $summary.ime_probe_channel = $imeTyped.data.channel
        Assert-Bench ($imeTyped.data.channel -ceq 'ime_commit' -and $imeTyped.data.committed -is [bool] -and $imeTyped.data.committed -and $imeTyped.data.verified -is [bool] -and $imeTyped.data.verified -and $imeTyped.data.readback -ceq $imeProbeText) 'ime_commit_response_not_verified'
        $imeAfter = Get-BenchSnapshot 'ime-only-independent-readback'
        Assert-Bench ((Find-BenchInput $imeAfter).text -ceq $imeProbeText -and @($imeAfter.elements | Where-Object { $_.source -ceq 'a11y' -and $_.text -ceq '无障碍 SET_TEXT 拒绝次数：1' }).Count -eq 1) 'ime_commit_target_text_or_rejection_count_mismatch'
        $summary.ime_set_text_rejections = 1; $summary.ime_text_readback_verified = $true; Restore-BenchIme; $summary.ime_probe_status = 'input_and_restore_verified_pending_audit'
    }
    return @{ Denied = $denied; Focused = $focused; Typed = $typed; ImeTyped = $imeTyped }
}
function Assert-BenchModeAudit($Audit, $ModeData) {
    if ($R5ObservationOnly) { Assert-BenchR5Observations $Audit $script:r5Routes $ModeData.ProcessId; $summary.r5_observation_verified = $true; return }
    if ($HumanAllowProbe)   { Assert-BenchHumanAllowAudit $Audit $ModeData; $summary.human_allow_verified = $true; $summary.confirmation_result = 'allowed'; return }
    if ($R5FailureProbe)    { Assert-BenchR5FailureAudit $Audit $ModeData; $summary.r5_failure_verified = $true; return }
    if ($StaleAllowProbe)   { Assert-BenchStaleAudit $Audit $ModeData; $summary.stale_allow_verified = $true; $summary.stale_target_callback_zero_verified = $true; $summary.confirmation_result = 'allowed_stale'; return }
    $find = { param($id) @($Audit | Where-Object { $null -ne $_ -and $_.id -ceq $id })[0] }
    $blk = & $find $ModeData.Denied.audit_id; Assert-Bench ($blk.tool -ceq 'ui_action' -and $blk.result -ceq 'E_CONFIRM_TIMEOUT') 'timeout_audit_mismatch'
    $foc = & $find $ModeData.Focused.audit_id; Assert-Bench ($foc.result -ceq 'E_VERIFY_FAIL' -and $foc.channel -ceq 'a11y') 'accessibility_focus_negative_audit_mismatch'
    $inp = & $find $ModeData.Typed.audit_id; Assert-Bench ($inp.result -ceq 'OK' -and $inp.channel -ceq 'a11y') 'ordinary_action_audit_mismatch'
    if ($ImeProbe) {
        $ie = & $find $ModeData.ImeTyped.audit_id; $ih = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($imeProbeText))).ToLowerInvariant()
        Assert-Bench ($ie.tool -ceq 'type_text' -and $ie.result -ceq 'OK' -and $ie.channel -ceq 'a11y' -and $ie.args.text_length -eq $imeProbeText.Length -and $ie.args.text_sha256 -ceq $ih -and $null -eq $ie.args.PSObject.Properties['text']) 'ime_commit_audit_mismatch'
        Assert-Bench ($summary.ime_restore_verified -ceq $true) 'ime_restore_unproven'; $summary.ime_audit_verified = $true; $summary.ime_probe_status = 'passed'
    }
}
function Remove-BenchOwnedForward {
    if ($script:forwardAdded -and $null -ne $server -and -not $server.Process.HasExited) { try { [void](Invoke-BenchAdb @('forward','--remove',"tcp:$HttpPort") 'remove-owned-forward' 10) } catch {} }
}

if ($MyInvocation.InvocationName -eq '.') { return }

$clock = [Diagnostics.Stopwatch]::StartNew()
$server = $null; $emulator = $null; $script:client = $null; $script:token = $null
$script:forwardAdded = $false; $script:emulatorVerified = $false; $script:imeState = $null; $script:imeRestoreAttempted = $false
$script:commandIndex = 0; $script:rpcId = 0; $script:auditIds = [Collections.Generic.List[string]]::new(); $script:r5Routes = [ordered]@{}; $script:phase = 'preflight'
$summary = [ordered]@{
    schema = 'local-testbench/v1'; status = 'failed'; mode = $(if ($Run) { 'run' } else { 'preflight' })
    source_sha = 'UNKNOWN'; source_clean = $false; fixed_source_verified = $false
    gateway_apk_sha256 = 'UNKNOWN'; target_apk_sha256 = 'UNKNOWN'; gateway_certificate_sha256 = 'UNKNOWN'; target_certificate_sha256 = 'UNKNOWN'
    expected_api = 36; actual_api = 'UNKNOWN'; serial = "emulator-$ConsolePort"; avd_name = 'UNKNOWN'
    acceleration_verified = $false; available_memory_mb = 'UNKNOWN'; isolated_adb_server_port = $AdbServerPort; server_pid = 'UNKNOWN'; emulator_pid = 'UNKNOWN'
    adb_usb_initialization_requested = 'disabled'; adb_mdns_requested = 'disabled'; adb_emulator_discovery_requested = 'enabled'
    initial_isolated_device_table_empty = 'UNKNOWN'; physical_device_commands = 0; approval_injected = $false; token_logged = $false
    routes_verified = @(); ordinary_actions_verified = @(); confirmation_result = 'UNKNOWN'
    verification_scope = $(if ($R5FailureProbe) { 'r5_failure_only' } elseif ($StaleAllowProbe) { 'stale_allow_only' } elseif ($HumanAllowProbe) { 'human_allow_only' } elseif ($R5ObservationOnly) { 'r5_observation_only' } else { 'full_testbench' })
    r5_observation_verified = $false; human_allow_requested = [bool]$HumanAllowProbe; human_allow_verified = $false
    r5_failure_requested = [bool]$R5FailureProbe; r5_failure_verified = $false; r5_strong_negative_verified = $false
    stale_allow_requested = [bool]$StaleAllowProbe; stale_allow_verified = $false; stale_target_callback_zero_verified = $false
    actor_attempt = $(if ($StaleAllowProbe) { 'assistant_computer_use' } elseif ($R5FailureProbe) { 'host_deterministic_mcp' } else { 'unspecified' })
    touch_exploration_setting = 'UNKNOWN'; touch_exploration_enabled = 'UNKNOWN'; input_focus_before = 'UNKNOWN'; input_focus_after_focus_probe = 'UNKNOWN'
    accessibility_focus_result = 'UNKNOWN'; accessibility_focus_negative_verified = $false; callback_count_before = 'UNKNOWN'; callback_count_after = 'UNKNOWN'; audit_verified = $false
    ime_probe_requested = [bool]$ImeProbe; ime_probe_started = $false; ime_probe_status = $(if ($ImeProbe) { 'not_run' } else { 'not_requested' })
    ime_probe_channel = 'UNKNOWN'; ime_original_default = 'UNKNOWN'; ime_original_enabled = 'UNKNOWN'; ime_selected_default = 'UNKNOWN'
    ime_set_text_rejections = 'UNKNOWN'; ime_text_readback_verified = $false; ime_audit_verified = $false
    ime_restore_attempted = $false; ime_restore_verified = 'UNKNOWN'; ime_restore_reason = 'UNKNOWN'
    emulator_process_stopped = 'UNKNOWN'; adb_server_process_stopped = 'UNKNOWN'; declared_ports_released = 'UNKNOWN'; remaining_listener_owners = @()
    cleanup_proven = $false; failure_phase = 'UNKNOWN'; failure_reason = 'UNKNOWN'; runtime_acceptance = $false; production_execution_grant = $false
}

$script:output = [IO.Path]::GetFullPath($OutputDirectory)
Assert-BenchLocalPath $script:output (Join-Path $repoRoot '.checks') | Out-Null
Assert-Bench (-not (Test-Path -LiteralPath $script:output)) 'output_directory_already_exists'
New-Item -ItemType Directory -Path $script:output -Force | Out-Null
try {
    Assert-Bench (-not ($Run -and $PrepareOnly)) 'run_and_prepare_only_conflict'
    Assert-Bench (-not ($R5ObservationOnly -and $ImeProbe)) 'r5_observation_and_ime_probe_conflict'
    Assert-Bench (-not ($HumanAllowProbe -and ($R5ObservationOnly -or $ImeProbe))) 'human_allow_mode_conflict'
    if ($R5FailureProbe -or $StaleAllowProbe) { Assert-Bench (@(@($ImeProbe,$R5ObservationOnly,$HumanAllowProbe,$R5FailureProbe,$StaleAllowProbe) | Where-Object { $_ }).Count -eq 1) 'negative_probe_mode_conflict' }
    Assert-Bench ($ConsolePort % 2 -eq 0 -and $RuntimeSeconds -ge ($BootTimeoutSeconds + 180)) 'invalid_ports_or_runtime_budget'
    if ($ImeProbe) { Assert-Bench ($RuntimeSeconds -ge ($BootTimeoutSeconds + 300)) 'ime_probe_requires_additional_runtime_budget' }
    $ports = @($AdbServerPort, $ConsolePort, ($ConsolePort + 1), $HttpPort)
    Assert-Bench (@($ports | Select-Object -Unique).Count -eq 4) 'ports_not_distinct'
    Assert-Bench (@([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | Where-Object { $_.Port -in $ports }).Count -eq 0) 'declared_port_already_in_use'

    $sdk = Assert-BenchLocalPath $SdkRoot $repoRoot; $script:adb = Join-Path $sdk 'platform-tools/adb.exe'; $emulatorExe = Join-Path $sdk 'emulator/emulator.exe'
    $signer = (Resolve-Path -LiteralPath $ApkSignerPath).Path; $manager = (Resolve-Path -LiteralPath $AvdManagerPath).Path
    $gateway = (Resolve-Path -LiteralPath $GatewayApk).Path; $target = (Resolve-Path -LiteralPath $TargetApk).Path
    foreach ($p in @($script:adb, $emulatorExe, (Join-Path $JavaHome 'bin/java.exe'), (Join-Path $sdk 'system-images/android-36/google_apis/x86_64/package.xml'))) { Assert-Bench (Test-Path -LiteralPath $p -PathType Leaf) 'required_dependency_missing' }
    $summary.gateway_apk_sha256 = (Get-FileHash -LiteralPath $gateway -Algorithm SHA256).Hash.ToLowerInvariant()
    $summary.target_apk_sha256 = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
    Assert-Bench ($summary.gateway_apk_sha256 -ceq $ExpectedGatewaySha256.ToLowerInvariant() -and $summary.target_apk_sha256 -ceq $ExpectedTargetSha256.ToLowerInvariant()) 'apk_hash_mismatch'

    foreach ($d in @('home','tmp','avd-home','home/AppData/Local','home/AppData/Roaming')) { New-Item -ItemType Directory -Path (Join-Path $script:output $d) -Force | Out-Null }
    $childHome = Join-Path $script:output 'home'; $homeDrive = [IO.Path]::GetPathRoot($childHome).TrimEnd('\', '/'); $tmpDir = Join-Path $script:output 'tmp'
    $script:childEnvironment = @{
        JAVA_HOME = [IO.Path]::GetFullPath($JavaHome); ANDROID_HOME = $sdk; ANDROID_SDK_ROOT = $sdk
        ANDROID_USER_HOME = $childHome; ANDROID_EMULATOR_HOME = $childHome; ANDROID_AVD_HOME = (Join-Path $script:output 'avd-home')
        HOME = $childHome; USERPROFILE = $childHome; HOMEDRIVE = $homeDrive; HOMEPATH = $childHome.Substring($homeDrive.Length)
        LOCALAPPDATA = (Join-Path $childHome 'AppData/Local'); APPDATA = (Join-Path $childHome 'AppData/Roaming')
        TEMP = $tmpDir; TMP = $tmpDir; JAVA_TOOL_OPTIONS = "-Duser.home=`"$childHome`" -Djava.io.tmpdir=`"$tmpDir`""
        ANDROID_ADB_SERVER_PORT = "$AdbServerPort"; ADB_SERVER_SOCKET = "tcp:127.0.0.1:$AdbServerPort"; ADB_USB = '0'; ADB_MDNS = '0'; ADB_EMU = '1'
    }
    $summary.source_sha = Invoke-BenchNative 'git' @('rev-parse','HEAD') 'source-head'
    $summary.source_clean = [string]::IsNullOrWhiteSpace((Invoke-BenchNative 'git' @('status','--porcelain=v1','--untracked-files=normal') 'source-status'))
    Assert-Bench ($summary.source_sha -ceq $ExpectedSourceSha) 'source_sha_mismatch'
    Assert-Bench $summary.source_clean 'source_tree_dirty_not_a_fixed_candidate'; $summary.fixed_source_verified = $true
    foreach ($pair in @(@('gateway_certificate_sha256',$gateway,'gateway-public-certificate'), @('target_certificate_sha256',$target,'target-public-certificate'))) {
        $m = @([regex]::Matches((Invoke-BenchNative $signer @('verify','--print-certs',$pair[1]) $pair[2] 30), '(?m)^Signer #\d+ certificate SHA-256 digest: ([0-9a-fA-F]{64})\s*$'))
        Assert-Bench ($m.Count -eq 1) 'apk_public_signer_ambiguous'; $summary[$pair[0]] = $m[0].Groups[1].Value.ToLowerInvariant()
    }
    Set-BenchPhase 'inputs_verified'
    if (-not $Run) { $summary.status = 'prepared_not_run'; return }

    Set-BenchPhase 'host_admission'
    Assert-Bench ((Invoke-BenchNative $emulatorExe @('-accel-check') 'acceleration-check' 20) -match '(?m)^0\s*$') 'emulator_acceleration_unavailable'; $summary.acceleration_verified = $true
    try { $summary.available_memory_mb = [int]((Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).FreePhysicalMemory / 1024) } catch { throw 'host_memory_probe_unavailable' }
    Assert-Bench ($summary.available_memory_mb -ge 4096) 'insufficient_available_memory'
    $nonce = [guid]::NewGuid().ToString('N').Substring(0, 12); $summary.avd_name = "agent-testbench-$nonce"; Set-BenchPhase 'create_avd'
    [void](Invoke-BenchNative $manager @('create','avd','--name',$summary.avd_name,'--package','system-images;android-36;google_apis;x86_64','--device','pixel_5','--path',(Join-Path $script:output 'avd')) 'create-avd' 120 "no`n")
    Assert-Bench (Test-Path -LiteralPath (Join-Path $script:output 'avd/config.ini')) 'avd_not_created_in_declared_directory'

    Set-BenchPhase 'start_isolated_adb'
    $server = Start-BenchProcess $script:adb @('-L',"tcp:$AdbServerPort",'--one-device',"local-testbench-no-usb-$nonce",'server','nodaemon')
    $summary.server_pid = $server.Process.Id; $serverReady = $false
    foreach ($a in 1..20) { Assert-Bench (-not $server.Process.HasExited) 'isolated_adb_server_start_failed'; if (@(Get-BenchPortListeners @($AdbServerPort)).Count -gt 0) { Assert-BenchOwnedServer; $serverReady = $true; break }; Start-Sleep -Milliseconds 100 }
    Assert-Bench $serverReady 'isolated_adb_server_listen_timeout'
    Set-BenchPhase 'verify_empty_isolated_adb'
    Assert-Bench (@(Get-BenchDeviceRows (Invoke-BenchAdb @('devices') 'pre-emulator-empty-devices' 10)).Count -eq 0) 'isolated_adb_not_empty_before_emulator'; $summary.initial_isolated_device_table_empty = $true

    Set-BenchPhase 'start_emulator'
    $emulator = Start-BenchProcess $emulatorExe (Get-BenchEmulatorArguments $summary.avd_name $ConsolePort ($HumanAllowProbe -or $StaleAllowProbe))
    $summary.emulator_pid = $emulator.Process.Id; $bootLimit = $clock.Elapsed.TotalSeconds + $BootTimeoutSeconds; $online = $false; $esc = [regex]::Escape($summary.serial)
    while ($clock.Elapsed.TotalSeconds -lt $bootLimit) {
        Assert-BenchRemaining 180; Assert-Bench (-not $emulator.Process.HasExited) 'emulator_exited_before_boot'
        $rows = @(Get-BenchDeviceRows (Invoke-BenchAdb @('devices') 'isolated-devices' 10))
        Assert-Bench (@($rows | Where-Object { $_ -cnotmatch "^$esc\s+(device|offline|unauthorized)(?:\s|$)" }).Count -eq 0) 'foreign_device_on_isolated_server'
        if (@($rows | Where-Object { $_ -cmatch "^$esc\s+device\b" }).Count -eq 1 -and (Invoke-BenchAdb @('shell','getprop','sys.boot_completed') 'boot-complete' 10) -ceq '1') { $online = $true; break }
        Start-Sleep -Seconds 2
    }
    Assert-Bench $online 'emulator_boot_timeout'
    $actualApi = Invoke-BenchAdb @('shell','getprop','ro.build.version.sdk') 'api-identity' 10
    Assert-Bench ((((Invoke-BenchAdb @('emu','avd','name') 'avd-identity' 10) -split '[\r\n]+')[0] -ceq $summary.avd_name) -and $actualApi -ceq '36' -and (Invoke-BenchAdb @('shell','getprop','ro.kernel.qemu') 'qemu-identity' 10) -ceq '1') 'emulator_identity_mismatch'
    $summary.actual_api = $actualApi; $script:emulatorVerified = $true

    Set-BenchPhase 'install_and_bind'
    foreach ($app in @(@{ Path = $gateway; Pkg = 'dev.magina.gateway'; Hash = $summary.gateway_apk_sha256 }, @{ Path = $target; Pkg = 'dev.magina.testtarget'; Hash = $summary.target_apk_sha256 })) {
        [void](Invoke-BenchAdb @('install','-g',$app.Path) "install-$($app.Pkg)" 90)
        $inst = Invoke-BenchAdb @('shell','pm','path',$app.Pkg) "package-$($app.Pkg)" 15
        Assert-Bench ($inst -cmatch '^package:/[^\r\n]+/base\.apk$') 'installed_package_path_ambiguous'
        Assert-Bench (((Invoke-BenchAdb @('shell','sha256sum',$inst.Substring(8)) "package-hash-$($app.Pkg)" 20) -split '\s+')[0] -ceq $app.Hash) 'installed_apk_hash_mismatch'
    }
    foreach ($s in @(
        @(@('shell','settings','put','secure','enabled_accessibility_services','dev.magina.gateway/.a11y.GatewayA11yService'), 'enable-owned-accessibility'),
        @(@('shell','settings','put','secure','accessibility_enabled','1'), 'accessibility-enabled'),
        @(@('shell','cmd','appops','set','dev.magina.gateway','SYSTEM_ALERT_WINDOW','allow'), 'owned-overlay-permission')
    )) { [void](Invoke-BenchAdb $s[0] $s[1]) }
    Invoke-BenchGatewayStartup
    $ts = Invoke-BenchAdb @('shell','settings','get','secure','touch_exploration_enabled') 'touch-exploration-setting'
    $summary.touch_exploration_setting = if ($ts -cin @('0','1')) { $ts } else { 'UNKNOWN' }

    Set-BenchPhase 'real_mcp_chain'
    Assert-Bench ((Invoke-BenchRpc 'initialize' @{ protocolVersion = '2025-03-26'; capabilities = @{}; clientInfo = @{ name = 'local-testbench'; version = '1' } } 'initialize').protocolVersion -ceq '2025-03-26') 'mcp_protocol_mismatch'
    $tools = Invoke-BenchRpc 'tools/list' @{} 'tools-list'
    $reqTools = @('foreground_app','intent_send') + $(if (-not ($R5ObservationOnly -or $R5FailureProbe)) { @('ui_snapshot','ui_action') } else { @() }) + $(if ($ImeProbe) { @('type_text') } else { @() })
    foreach ($rt in $reqTools) { Assert-Bench ($tools.tools.name -ccontains $rt) 'required_gateway_tool_missing' }
    $modeData = Invoke-BenchModeRun

    Set-BenchPhase 'collect_audit'
    $lines = [Collections.Generic.List[string]]::new()
    foreach ($f in ((Invoke-BenchAdb @('shell','run-as','dev.magina.gateway','ls','files/audit') 'audit-file-list') -split '\r?\n')) {
        Assert-Bench ($f -cmatch '^[0-9]{8}\.jsonl$') 'unexpected_audit_filename'
        foreach ($l in ((Invoke-BenchAdb @('shell','run-as','dev.magina.gateway','cat',"files/audit/$f") 'audit-lines') -split '\r?\n' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) { $lines.Add($l) }
    }
    [IO.File]::WriteAllText((Join-Path $script:output 'audit.jsonl'), ($lines -join "`n") + "`n", $encoding)
    $audit = @($lines | ForEach-Object { $_ | ConvertFrom-Json -Depth 30 -DateKind String })
    foreach ($id in $script:auditIds) { Assert-Bench (@($audit | Where-Object { $null -ne $_ -and $_.id -ceq $id }).Count -eq 1) 'audit_id_missing_or_duplicate' }
    Assert-BenchModeAudit $audit $modeData; $summary.audit_verified = $true; $summary.status = 'passed'
} catch {
    $summary.failure_phase = $script:phase; $reason = $_.Exception.Message
    $summary.failure_reason = if ($reason -cmatch '^[a-z][a-z0-9_-]+$') { $reason } else { "testbench_exception_$($_.Exception.GetType().Name)" }
    if ($summary.ime_probe_started) { $summary.ime_probe_status = 'failed' }
} finally {
    if ($null -ne $script:imeState -and -not $script:imeRestoreAttempted) {
        try { Restore-BenchIme } catch {
            $summary.ime_restore_verified = $false; $rr = $_.Exception.Message
            $summary.ime_restore_reason = if ($rr -cmatch '^[a-z][a-z0-9_-]+$') { $rr } else { "ime_restore_exception_$($_.Exception.GetType().Name)" }
        }
    }
    $script:token = $null; if ($null -ne $script:client) { $script:client.Dispose() }; Remove-BenchOwnedForward
    if ($null -ne $emulator) {
        try {
            if ($script:emulatorVerified -and -not $emulator.Process.HasExited) { try { [void](Invoke-BenchAdb @('emu','kill') 'stop-owned-emulator' 10) } catch {} }
            if (-not $emulator.Process.WaitForExit(15000)) { $emulator.Process.Kill($true); $emulator.Process.WaitForExit() }
            $summary.emulator_process_stopped = $emulator.Process.HasExited; [void](Save-BenchProcess $emulator 'emulator')
        } catch { $summary.emulator_process_stopped = $false } finally { $emulator.Process.Dispose() }
    }
    if ($null -ne $server) {
        try {
            if (-not $server.Process.HasExited) { $server.Process.Kill($true); $server.Process.WaitForExit() }
            $summary.adb_server_process_stopped = $server.Process.HasExited; [void](Save-BenchProcess $server 'adb-server')
        } catch { $summary.adb_server_process_stopped = $false } finally { $server.Process.Dispose() }
        try {
            $rem = @(Get-BenchPortListeners @($AdbServerPort, $ConsolePort, ($ConsolePort + 1), $HttpPort))
            $summary.remaining_listener_owners = @($rem | Select-Object LocalAddress, LocalPort, OwningProcess); $summary.declared_ports_released = ($rem.Count -eq 0)
            if (@($rem | Where-Object LocalPort -EQ $AdbServerPort).Count -gt 0) { $summary.adb_server_process_stopped = $false }
            if (@($rem | Where-Object { $_.LocalPort -in @($ConsolePort, ($ConsolePort + 1)) }).Count -gt 0) { $summary.emulator_process_stopped = $false }
        } catch { $summary.declared_ports_released = 'UNKNOWN'; $summary.adb_server_process_stopped = $false }
    }
    if ($summary.status -ceq 'passed' -and ($summary.emulator_process_stopped -cne $true -or $summary.adb_server_process_stopped -cne $true -or $summary.declared_ports_released -cne $true)) {
        $summary.status = 'failed'; $summary.failure_phase = 'cleanup'; $summary.failure_reason = 'owned_process_shutdown_unproven'
    }
    $summary.elapsed_seconds = [int]$clock.Elapsed.TotalSeconds; Write-BenchJson 'summary.json' $summary
    Write-Host "local testbench: $($summary.status); phase=$($script:phase); production_execution_grant=false"
}
if ($summary.status -cnotin @('passed','prepared_not_run')) { exit 1 }
