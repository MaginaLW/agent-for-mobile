#Requires -Version 7.5
# 本地测试台离线单测总套件（覆盖 startup / r5 / human-ready / human-allow / r5-failure / stale-allow / CLI 模式互斥）。
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$driver = Join-Path $repoRoot 'scripts/run-local-testbench.ps1'
$pwsh = (Get-Process -Id $PID).Path
$script:passed = 0; $script:caseIdx = 0; $script:scratchRoots = [Collections.Generic.List[string]]::new()

# 直接 dot-source 生产脚本加载全部生产函数（无需 AST 切片），零原生/SDK/ADB 副作用。
. $driver -SdkRoot 'x' -AvdManagerPath 'x' -JavaHome 'x' -ApkSignerPath 'x' -GatewayApk 'x' -TargetApk 'x' `
    -ExpectedSourceSha ('a' * 40) -ExpectedGatewaySha256 ('b' * 64) -ExpectedTargetSha256 ('c' * 64) -OutputDirectory 'x'

function Check([string]$Name, [scriptblock]$Body) { & $Body; $script:passed++; Write-Host "PASS $Name" }
function Expect-Rejected([scriptblock]$Body, [string]$Reason) {
    $msg = $null; try { & $Body } catch { $msg = $_.Exception.Message }
    if ($msg -cne $Reason) { throw "Expected $Reason, got $msg" }
}
function New-BenchSnap([int]$Count) {
    [pscustomobject]@{
        ok = $true; audit_id = 'a-000002'
        ctx = [pscustomobject]@{ app = 'dev.magina.testtarget'; foreground_known = $true }
        data = [pscustomobject]@{ truncated = $false; elements = @(
            [pscustomobject]@{ text = "本地发送回调次数：$Count"; role = 'text'; source = 'a11y'; ref = 'count-1' },
            [pscustomobject]@{ text = '发送（仅本地计数）'; role = 'button'; source = 'a11y'; ref = 'node-1' }
        ) }
    }
}
function New-BenchObs([string]$Id, [string]$Poll, [int]$Base = 100) {
    $o = [ordered]@{ v = 1; available = $true; audit_id = $Id; pid = 1234; process_instance = '12345678-1234-4234-8234-123456789abc'; dispatch = 'returned'; dispatch_entered_ms = $Base; dispatch_returned_ms = ($Base + 1); poll = $Poll; poll_start_ms = ($Base + 2); poll_end_ms = $(if ($Poll -ceq 'timeout') { $Base + 3002 } else { $Base + 200 }); checks = 15 }
    return ';r5_observation=' + ($o | ConvertTo-Json -Compress)
}
function New-BenchReceipt([string]$Nonce) {
    [ordered]@{ schema = 1; source = 'test_target_onCreate'; scenario = 'r5_no_display_finish'; nonce = $Nonce; package = 'dev.magina.testtarget'; component = 'dev.magina.testtarget.R5NoDisplayActivity'; pid = 4321; process_start_elapsed_realtime_ms = 50; received_elapsed_realtime_ms = 200 }
}
function Set-ObsKey($Entry, [string]$Key, $Value) {
    $o = $Entry.note.Substring(';r5_observation='.Length) | ConvertFrom-Json -AsHashtable
    $o[$Key] = $Value; $Entry.note = ';r5_observation=' + ($o | ConvertTo-Json -Compress)
}

try {
    # ==================== 1. Startup / Health / Redaction / Forward Cleanup ====================
    $startupRoot = Join-Path $repoRoot ('.checks/testbench-offline-' + [guid]::NewGuid().ToString('N'))
    [void]$script:scratchRoots.Add($startupRoot)
    New-Item -ItemType Directory -Path $startupRoot -Force | Out-Null

    function Invoke-StartupCase([hashtable]$Opt = @{}) {
        $script:caseIdx++
        $script:output = Join-Path $startupRoot "startup-$($script:caseIdx)"
        New-Item -ItemType Directory -Path $script:output -Force | Out-Null
        $script:clock = [pscustomobject]@{ Elapsed = [pscustomobject]@{ TotalSeconds = $(if ($Opt.ContainsKey('ElapsedSeconds')) { [double]$Opt.ElapsedSeconds } else { 0.0 }) } }
        $script:commandIndex = 0; $script:adb = 'fixture-adb'
        $script:server = [pscustomobject]@{ Process = [pscustomobject]@{ Id = 123; HasExited = $false } }
        $script:AdbServerPort = 5039; $script:HttpPort = 18848; $script:summary = @{ serial = 'emulator-5580' }
        $script:sf = @{ Ready = $false; ReadyAfter = 1; HealthNever = $false; HealthBody = 'ok'; ReadFailure = $false; Reads = 0; HealthReqs = 0; Sleeps = 0; Removals = 0; FakeToken = ('d' * 32); Calls = [Collections.Generic.List[string]]::new(); Waits = [Collections.Generic.List[object]]::new() }
        foreach ($k in $Opt.Keys) { if ($k -cne 'RuntimeSeconds') { $script:sf[$k] = $Opt[$k] } }

        function Get-BenchPortListeners([int[]]$Ports) { [pscustomobject]@{ LocalAddress = '127.0.0.1'; LocalPort = 5039; OwningProcess = 123 } }
        function Start-BenchProcess([string]$File, [string[]]$Arguments, [string]$InputText = '') {
            if ($File -cne 'fixture-adb' -or ($Arguments[0..5] -join '|') -cne '-H|127.0.0.1|-P|5039|-s|emulator-5580') { throw 'Unexpected native target' }
            $cmd = $Arguments[6..($Arguments.Count - 1)] -join ' '; $ec = 0; $out = ''; $err = ''
            switch -Regex ($cmd) {
                '^shell am start -n dev\.magina\.gateway/\.MainActivity$' { $op = 'activity-start'; break }
                '^shell run-as dev\.magina\.gateway am start-foreground-service ' { $op = 'service-start'; break }
                '^shell run-as dev\.magina\.gateway cat shared_prefs/gateway\.xml$' {
                    $op = 'credential'; $script:sf.Reads++
                    if (-not $script:sf.Ready -or $script:sf.ReadFailure) { $ec = 7; $out = $script:sf.FakeToken; $err = "leak $($script:sf.FakeToken)" }
                    else { $out = "<map><string name=`"token`">$($script:sf.FakeToken)</string></map>" }
                    break
                }
                '^forward --no-rebind tcp:18848 tcp:8848$' { $op = 'forward'; break }
                '^forward --remove tcp:18848$' { $op = 'remove-forward'; $script:sf.Removals++; break }
                default { throw "Unexpected native command: $cmd" }
            }
            $script:sf.Calls.Add($op)
            $p = [pscustomobject]@{ Id = 123; HasExited = $false; ExitCode = $ec; Operation = $op }
            $p | Add-Member ScriptMethod WaitForExit { param([int]$ms) $script:sf.Waits.Add([pscustomobject]@{ Op = $this.Operation; Ms = $ms }); return $true }
            $p | Add-Member ScriptMethod Dispose {}
            return [pscustomobject]@{ Process = $p; Stdout = [Threading.Tasks.Task]::FromResult[string]($out); Stderr = [Threading.Tasks.Task]::FromResult[string]($err) }
        }
        function Invoke-WebRequest([string]$Uri, [int]$TimeoutSec) {
            if ($Uri -cne 'http://127.0.0.1:18848/health' -or $TimeoutSec -ne 2) { throw 'Unexpected health request' }
            $script:sf.HealthReqs++; $script:sf.Calls.Add('health')
            if ($script:sf.HealthNever -or $script:sf.HealthReqs -lt $script:sf.ReadyAfter) { throw 'not ready' }
            if ($script:sf.HealthBody.Trim() -ceq 'ok') { $script:sf.Ready = $true }
            return [pscustomobject]@{ Content = $script:sf.HealthBody }
        }
        function Start-Sleep([int]$Seconds) { if ($Seconds -ne 1) { throw 'Health interval changed' }; $script:sf.Sleeps++ }

        $script:forwardAdded = $false; $script:client = $null; $script:token = $null; $fail = $null; $tokOk = $false
        try { Invoke-BenchGatewayStartup; $tokOk = ($script:token -ceq $script:sf.FakeToken) }
        catch { $fail = $_.Exception.Message }
        finally {
            $fwd = $script:forwardAdded; $script:token = $null
            if ($null -ne $script:client) { $script:client.Dispose() }
            Remove-BenchOwnedForward
        }
        $credFiles = @(Get-ChildItem -LiteralPath $script:output -File | Where-Object Name -Match 'credential').Count
        $leaked = ($fail -like "*$($script:sf.FakeToken)*") -or (@(Get-ChildItem -LiteralPath $script:output -File | Where-Object { [IO.File]::ReadAllText($_.FullName).Contains($script:sf.FakeToken) }).Count -gt 0)
        return [pscustomobject]@{ Failure = $fail; Reads = $script:sf.Reads; HealthReqs = $script:sf.HealthReqs; Sleeps = $script:sf.Sleeps; Removals = $script:sf.Removals; Fwd = $fwd; TokOk = $tokOk; Calls = ($script:sf.Calls -join '|'); Waits = $script:sf.Waits; CredFiles = $credFiles; Leak = $leaked }
    }

    Check 'startup: health precedes single sensitive read and forward cleanup' {
        $r = Invoke-StartupCase
        if ($null -ne $r.Failure -or $r.Reads -ne 1 -or $r.HealthReqs -ne 1 -or -not $r.TokOk -or -not $r.Fwd -or $r.Removals -ne 1 -or $r.Leak -or $r.CredFiles -ne 0 -or
            $r.Calls -cne 'activity-start|service-start|forward|health|credential|remove-forward' -or (@($r.Waits | Where-Object Op -CEQ 'credential')[0].Ms -ne 20000)) { throw 'Startup ordering invalid' }
    }
    Check 'startup: delayed health retries then reads once' {
        $r = Invoke-StartupCase @{ ReadyAfter = 2 }
        if ($null -ne $r.Failure -or $r.HealthReqs -ne 2 -or $r.Sleeps -ne 1 -or $r.Reads -ne 1 -or $r.Calls -cne 'activity-start|service-start|forward|health|health|credential|remove-forward') { throw 'Delayed health invalid' }
    }
    foreach ($c in @(
        @('unready health stops before creds', @{ HealthNever = $true }, 'gateway_http_not_ready', 15, 0),
        @('uppercase health body rejected', @{ HealthBody = 'OK' }, 'gateway_http_not_ready', 15, 0),
        @('read failure is single redacted attempt', @{ ReadFailure = $true }, 'native_exit_owned-credential-in-memory', 1, 1),
        @('low budget reserve stops before health', @{ ElapsedSeconds = 751 }, 'runtime_budget_exhausted', 0, 0)
    )) {
        Check "startup: $($c[0])" {
            $r = Invoke-StartupCase $c[1]
            if ($r.Failure -cne $c[2] -or $r.HealthReqs -ne $c[3] -or $r.Reads -ne $c[4] -or -not $r.Fwd -or $r.Removals -ne 1 -or $r.Leak -or $r.CredFiles -ne 0) { throw "Startup negative failed: $($r | ConvertTo-Json -Compress)" }
        }
    }

    # ==================== 2. R5 Observation Only ====================
    function New-R5Fixture {
        $routes = [ordered]@{}; $audit = @(); $i = 0
        foreach ($r in @('list','search','conversation')) {
            $i++; $id = "a-$($i.ToString('D6'))"
            $routes[$r] = [pscustomobject]@{ ok = $true; audit_id = $id; data = [pscustomobject]@{ sent = $true; target_package = 'dev.magina.testtarget'; foreground_verified = $true; verification_scope = 'package'; verification_status = 'verified' } }
            $audit += ,[pscustomobject]@{ id = $id; tool = 'intent_send'; result = 'OK'; channel = 'intent'; args = [pscustomobject]@{ action = 'android.intent.action.VIEW'; package = 'dev.magina.testtarget'; uri = "agent-testbench://target/$r" }; note = (New-BenchObs $id 'hit' ($i * 1000)) }
        }
        return @{ Routes = $routes; Audit = $audit }
    }
    Check 'r5: three routes bind to matching audit notes' { $f = New-R5Fixture; Assert-BenchR5Observations $f.Audit $f.Routes 1234 }
    foreach ($c in @(
        @('missing third route', { param($f) $f.Routes.Remove('conversation') }, 'r5_route_or_process_missing'),
        @('missing audit', { param($f) $f.Audit = $f.Audit[1..2] }, 'r5_audit_missing_or_duplicate'),
        @('duplicate audit', { param($f) $f.Audit += ,$f.Audit[0] }, 'r5_audit_missing_or_duplicate'),
        @('reused response ID', { param($f) $f.Routes.search.audit_id = $f.Routes.list.audit_id }, 'r5_route_audit_id_invalid'),
        @('wrong route URI', { param($f) $f.Audit[0].args.uri = 'agent-testbench://target/search' }, 'r5_audit_route_mismatch'),
        @('response unverified', { param($f) $f.Routes.list.data.foreground_verified = $false }, 'r5_route_response_unverified'),
        @('response bool string', { param($f) $f.Routes.list.data.foreground_verified = 'True' }, 'r5_route_response_unverified'),
        @('missing note', { param($f) $f.Audit[0].note = '' }, 'r5_note_missing_or_duplicate'),
        @('duplicate marker', { param($f) $f.Audit[0].note += ';r5_observation={}' }, 'r5_note_missing_or_duplicate'),
        @('unavailable sentinel', { param($f) $f.Audit[0].note = ';r5_observation=unavailable' }, 'r5_note_invalid_json'),
        @('unavailable bool', { param($f) Set-ObsKey $f.Audit[0] available $false }, 'r5_note_identity_unverified'),
        @('availability string', { param($f) Set-ObsKey $f.Audit[0] available 'True' }, 'r5_note_identity_unverified'),
        @('wrong PID', { param($f) Set-ObsKey $f.Audit[0] pid 4321 }, 'r5_note_identity_unverified'),
        @('PID string', { param($f) Set-ObsKey $f.Audit[0] pid '1234' }, 'r5_note_identity_unverified'),
        @('wrong note audit ID', { param($f) Set-ObsKey $f.Audit[0] audit_id 'a-999999' }, 'r5_note_identity_unverified'),
        @('process instance changed', { param($f) Set-ObsKey $f.Audit[1] process_instance '12345678-1234-4234-8234-123456789abd' }, 'r5_process_instance_changed'),
        @('timeout poll rejected', { param($f) Set-ObsKey $f.Audit[0] poll 'timeout' }, 'r5_note_not_positive_landing'),
        @('zero checks rejected', { param($f) Set-ObsKey $f.Audit[0] checks 0 }, 'r5_note_not_positive_landing'),
        @('dispatch not returned', { param($f) Set-ObsKey $f.Audit[0] dispatch 'entered' }, 'r5_note_not_positive_landing'),
        @('reversed timestamps', { param($f) Set-ObsKey $f.Audit[0] poll_end_ms 0 }, 'r5_note_time_order_invalid'),
        @('missing timestamp', { param($f) Set-ObsKey $f.Audit[0] poll_start_ms $null }, 'r5_note_time_order_invalid'),
        @('string timestamp', { param($f) Set-ObsKey $f.Audit[0] poll_start_ms '1002' }, 'r5_note_time_order_invalid'),
        @('cross-call reversal', { param($f) Set-ObsKey $f.Audit[1] dispatch_entered_ms 100 }, 'r5_note_time_order_invalid')
    )) {
        Check "r5: $($c[0])" { $f = New-R5Fixture; & $c[1] $f; Expect-Rejected { Assert-BenchR5Observations $f.Audit $f.Routes 1234 } $c[2] }
    }

    # ==================== 3. Mode Pipelines (R5 / HumanAllow / HumanReady / R5Failure / StaleAllow) ====================
    function Reset-Mode([string]$Mode) {
        $script:R5ObservationOnly = ($Mode -ceq 'r5obs'); $script:HumanAllowProbe = ($Mode -ceq 'human')
        $script:R5FailureProbe = ($Mode -ceq 'r5fail'); $script:StaleAllowProbe = ($Mode -ceq 'stale'); $script:ImeProbe = $false
        $script:mode = $Mode; $script:RuntimeSeconds = 900; $script:clock = [pscustomobject]@{ Elapsed = [pscustomobject]@{ TotalSeconds = 0.0 } }
        $script:caseIdx++; $script:output = Join-Path $startupRoot "mode-$Mode-$($script:caseIdx)"
        $script:readyPath = Join-Path $script:output 'human-ready'; $script:cancelPath = Join-Path $script:output 'human-cancel'
        $script:signals = @{ $script:readyPath = 'leaf' }; $script:checkedPaths = [Collections.Generic.List[string]]::new()
        $script:sleeps = 0; $script:readyAfter = 0; $script:cancelAfter = 0
        $script:r5Routes = [ordered]@{}; $script:calls = [Collections.Generic.List[object]]::new(); $script:phases = [Collections.Generic.List[string]]::new()
        $script:audit = @(); $script:control = $null; $script:uri = $null
        $script:summary = @{ routes_verified = @(); callback_count_before = 'UNKNOWN'; callback_count_after = 'UNKNOWN'; confirmation_result = 'UNKNOWN'; r5_observation_verified = $false; human_allow_verified = $false; r5_failure_verified = $false; stale_allow_verified = $false; stale_target_callback_zero_verified = $false }
        $script:r5Fix = New-R5Fixture
        $script:fx = @{
            Before = (New-BenchSnap 0); After = (New-BenchSnap 1)
            FgApp = $(if ($Mode -ceq 'r5fail') { 'dev.magina.gateway' } else { 'dev.magina.testtarget' }); FgKnown = $true
            HumanResp = [pscustomobject]@{ ok = $true; audit_id = 'a-000003'; data = [pscustomobject]@{ done = $true }; ctx = [pscustomobject]@{ app = 'dev.magina.testtarget'; foreground_known = $true } }
            HumanAudit = @([pscustomobject]@{ id = 'a-000003'; tool = 'ui_action'; result = 'OK'; channel = 'a11y'; args = [pscustomobject]@{ ref = 'node-1'; action = 'click' }; note = 'risk=confirmation_required;confirmation=requested;confirmation=allowed;decided_via=overlay;context=rechecked' })
            BeforeRaw = 'R5_RECEIPTS_ABSENT'; AfterRaw = $null; ReceiptMut = $null; DupReceipt = $false; HistChanged = $false
            CntBeforeMut = $null; CntAfterMut = $null; StateMut = $null; AuditMut = $null; DupAudit = $false; ExtraAudit = $false
            GwAfter = '1234'; TargetAfter = '4321'; RespMut = $null
        }
    }
    function Set-BenchPhase([string]$Phase) { $script:phases.Add($Phase) }
    function Write-BenchJson([string]$Name, $Value) { if ($Name -cne 'stale-control.json') { throw 'Unexpected write' }; $script:control = $Value }
    function Test-Path([string]$LiteralPath, [string]$PathType = 'Any') {
        $script:checkedPaths.Add($LiteralPath)
        if (-not $script:signals.ContainsKey($LiteralPath)) { return $false }
        if ($PathType -ceq 'Leaf') { return ($script:signals[$LiteralPath] -cin @('leaf','reparse')) }
        return $true
    }
    function Get-Item([string]$LiteralPath, [switch]$Force) {
        $attr = if ($script:signals[$LiteralPath] -ceq 'reparse') { [IO.FileAttributes]::ReparsePoint } else { [IO.FileAttributes]::Normal }
        return [pscustomobject]@{ Attributes = $attr }
    }
    function Start-Sleep([int]$Milliseconds) {
        if ($Milliseconds -ne 250 -or $script:calls.Count -ne 0) { throw 'Nonlocal op while waiting ready' }
        $script:sleeps++; $script:clock.Elapsed.TotalSeconds++
        if ($script:readyAfter -gt 0 -and $script:sleeps -eq $script:readyAfter) { $script:signals[$script:readyPath] = 'leaf' }
        if ($script:cancelAfter -gt 0 -and $script:sleeps -eq $script:cancelAfter) { $script:signals[$script:cancelPath] = 'leaf' }
    }
    function Invoke-BenchTool([string]$Tool, $Arguments, [string]$Name, [int]$TimeoutSeconds = 25) {
        $script:calls.Add([pscustomobject]@{ Tool = $Tool; Name = $Name; Arguments = $Arguments; Timeout = $TimeoutSeconds })
        if ($Tool -ceq 'foreground_app') { return [pscustomobject]@{ ok = $true; ctx = [pscustomobject]@{ app = $script:fx.FgApp; foreground_known = $script:fx.FgKnown } } }
        if ($script:mode -ceq 'r5obs' -and $Tool -ceq 'intent_send') { return $script:r5Fix.Routes[$Name.Substring('route-'.Length)] }
        if ($script:mode -ceq 'human') {
            switch -CaseSensitive ($Tool) {
                'intent_send' { return [pscustomobject]@{ ok = $true } }
                'ui_snapshot' { if ($Name -ceq 'human-allow-before') { return $script:fx.Before }; if ($Name -ceq 'human-allow-after') { return $script:fx.After }; throw 'bad_snap' }
                'ui_action'   { return $script:fx.HumanResp }
            }
        }
        if ($Tool -ceq 'ui_snapshot' -and $Name -ceq 'stale-before') { return $script:fx.Before }
        if ($Tool -ceq 'intent_send' -and $script:mode -ceq 'stale') {
            $script:audit += ,[pscustomobject]@{ id = 'a-000001'; tool = 'intent_send'; result = 'OK'; channel = 'intent'; args = [pscustomobject]$Arguments; note = (New-BenchObs 'a-000001' 'hit') }
            return [pscustomobject]@{ ok = $true; audit_id = 'a-000001' }
        }
        if ($Tool -ceq 'intent_send' -and $script:mode -ceq 'r5fail') {
            if ($Arguments.ContainsKey('component') -or $Arguments.action -cne 'android.intent.action.VIEW' -or $Arguments.package -cne 'dev.magina.testtarget') { throw 'Bad R5 intent' }
            $script:uri = $Arguments.uri
            $resp = [pscustomobject]@{ ok = $false; audit_id = 'a-000003'; error = [pscustomobject]@{ code = 'E_VERIFY_FAIL'; channel = 'intent'; retryable = $false } }
            $script:audit += ,[pscustomobject]@{ id = 'a-000003'; tool = 'intent_send'; result = 'E_VERIFY_FAIL'; channel = 'intent'; args = [pscustomobject]$Arguments; note = (New-BenchObs 'a-000003' 'timeout') }
        } elseif ($Tool -ceq 'ui_action' -and $script:mode -ceq 'stale') {
            if ($Name -cne 'stale-allowed-click' -or $Arguments.action -cne 'click' -or $Arguments.ref -cne 'node-1' -or $TimeoutSeconds -le 60) { throw 'Bad stale click' }
            $resp = [pscustomobject]@{ ok = $false; audit_id = 'a-000003'; error = [pscustomobject]@{ code = 'E_STALE_REF'; channel = 'safety'; retryable = $false } }
            $script:audit += ,[pscustomobject]@{ id = 'a-000003'; tool = 'ui_action'; result = 'E_STALE_REF'; channel = 'safety'; args = [pscustomobject]$Arguments; note = 'confirmation=requested;confirmation=allowed;decided_via=overlay;context=rechecked' }
        } else { throw "Unexpected tool $Tool/$Name" }
        if ($null -ne $script:fx.RespMut) { & $script:fx.RespMut $resp }
        return $resp
    }
    function Invoke-BenchAdb([string[]]$Arguments, [string]$Name, [int]$TimeoutSeconds = 30) {
        $script:calls.Add([pscustomobject]@{ Tool = 'adb'; Name = $Name; Arguments = $Arguments })
        switch -CaseSensitive ($Name) {
            { $_ -cin @('r5-process-before','r5-failure-process-before','stale-gateway-process-before') } { return '1234' }
            { $_ -cin @('r5-process-after','r5-failure-process-after','stale-gateway-process-after') } { return $script:fx.GwAfter }
            'stale-target-process-before' { return '4321' }
            'stale-target-process-after' { return $script:fx.TargetAfter }
            'r5-receipts-before' { return $script:fx.BeforeRaw }
            'r5-receipts-after' {
                if ($null -ne $script:fx.AfterRaw) { return $script:fx.AfterRaw }
                $row = New-BenchReceipt $script:uri.Substring('agent-testbench://r5/finish?nonce='.Length)
                if ($null -ne $script:fx.ReceiptMut) { & $script:fx.ReceiptMut $row }
                $line = $row | ConvertTo-Json -Compress
                $pre = if ($script:fx.BeforeRaw -ceq 'R5_RECEIPTS_ABSENT') { '' } else { $script:fx.BeforeRaw + "`n" }
                if ($script:fx.HistChanged) { $pre = $pre.Replace('"received_elapsed_realtime_ms":200', '"received_elapsed_realtime_ms":201') }
                if ($script:fx.DupReceipt) { $line += "`n$line" }
                return $pre + $line
            }
            'stale-counter-before' { $r = [ordered]@{ schema = 1; process_id = 4321; activity_instance = '12345678-1234-4234-8234-123456789abd'; page_generation = 3; page_generated_elapsed_realtime_ms = 200; callback_count = 0 }; if ($script:fx.CntBeforeMut) { & $script:fx.CntBeforeMut $r }; return ($r | ConvertTo-Json -Compress) }
            'stale-counter-after'  { $r = [ordered]@{ schema = 1; process_id = 4321; activity_instance = '12345678-1234-4234-8234-123456789abd'; page_generation = 3; page_generated_elapsed_realtime_ms = 200; callback_count = 0 }; if ($script:fx.CntAfterMut) { & $script:fx.CntAfterMut $r }; return ($r | ConvertTo-Json -Compress) }
            'stale-device-clock'   { return '1700000000' }
            'stale-confirm-state'  { $st = [ordered]@{ run_id = $script:control.run_id; confirm_id = 'abcdef123456'; state = 'allowed'; tool = 'ui_action'; time = '2023-11-14T22:13:21Z'; leg = 'stale'; nonce = $script:control.nonce; action = 'click'; initial_package = 'dev.magina.testtarget'; evidence_file = 'confirmation-abcdef123456.png'; decided_via = 'overlay'; card_visible = $true; capture_attempts = 1 }; if ($script:fx.StateMut) { & $script:fx.StateMut $st }; return ($st | ConvertTo-Json -Compress) }
            { $_ -cin @('stale-control-upload','stale-control-install','stale-control-mode','stale-control-temp-remove') } { return '' }
            default { throw "Unexpected adb $Name" }
        }
    }
    function Run-ModePipeline {
        $md = Invoke-BenchModeRun
        $aud = @(if ($script:mode -ceq 'r5obs') { $script:r5Fix.Audit } elseif ($script:mode -ceq 'human') { $script:fx.HumanAudit } else { $script:audit })
        if ($script:fx.DupAudit) { $aud += ,$aud[-1] }
        if ($script:fx.ExtraAudit) { $x = $aud[-1] | ConvertTo-Json -Depth 20 | ConvertFrom-Json; $x.id = 'a-999999'; $aud += ,$x }
        if ($null -ne $script:fx.AuditMut) { & $script:fx.AuditMut $aud }
        Assert-BenchModeAudit $aud $md
    }

    Check 'r5obs pipeline: three routes only, no snapshot/action, no human-ready barrier' {
        Reset-Mode 'r5obs'; Run-ModePipeline
        if (-not $summary.r5_observation_verified -or ($summary.routes_verified -join ',') -cne 'list,search,conversation' -or ($script:phases -ccontains 'await_human_ready') -or
            ($script:calls.Name -join '|') -cne 'r5-process-before|route-list|route-list-foreground|route-search|route-search-foreground|route-conversation|route-conversation-foreground|r5-process-after') { throw 'R5 pipeline mismatch' }
        Reset-Mode 'r5obs'; $script:fx.GwAfter = '1235'; Expect-Rejected { Run-ModePipeline } 'r5_process_identity_changed'
    }
    Check 'human-allow pipeline: ready -> single click -> count 0 to 1 -> overlay audit' {
        Reset-Mode 'human'; Run-ModePipeline
        if (-not $summary.human_allow_verified -or $summary.confirmation_result -cne 'allowed' -or $summary.callback_count_before -ne 0 -or $summary.callback_count_after -ne 1 -or
            ($script:phases -join ',') -cne 'await_human_ready,human_ready_received,await_human_allow' -or
            ($script:calls.Name -join '|') -cne 'route-conversation|route-conversation-foreground|human-allow-before-foreground|human-allow-before|human-allowed-click|human-allow-after-foreground|human-allow-after') { throw 'Human allow mismatch' }
    }

    # Human-ready barrier cases
    Check 'human-ready: delayed ready waits locally without resetting clock' {
        Reset-Mode 'human'; $script:signals = @{}; $script:readyAfter = 2; $script:clock.Elapsed.TotalSeconds = 5; Run-ModePipeline
        if ($script:sleeps -ne 2 -or $script:clock.Elapsed.TotalSeconds -ne 7 -or @($script:calls | Where-Object Tool -CEQ 'ui_action').Count -ne 1) { throw 'Delayed ready invalid' }
    }
    foreach ($c in @(
        @('no signal hits budget reserve', { $script:signals = @{}; $script:clock.Elapsed.TotalSeconds = 748 }, 'runtime_budget_exhausted'),
        @('exhausted reserve ignores ready', { $script:clock.Elapsed.TotalSeconds = 750 }, 'runtime_budget_exhausted'),
        @('old output marker ignored', { $script:signals = @{ (Join-Path $startupRoot 'old/human-ready') = 'leaf' }; $script:clock.Elapsed.TotalSeconds = 748 }, 'runtime_budget_exhausted'),
        @('cancel stops before gateway', { $script:signals = @{ $script:cancelPath = 'leaf' } }, 'human_ready_cancelled'),
        @('cancel wins over ready', { $script:signals[$script:cancelPath] = 'leaf' }, 'human_ready_cancelled'),
        @('delayed cancel stops locally', { $script:signals = @{}; $script:cancelAfter = 1 }, 'human_ready_cancelled'),
        @('ready dir rejected', { $script:signals[$script:readyPath] = 'container' }, 'human_ready_signal_not_leaf'),
        @('ready reparse rejected', { $script:signals[$script:readyPath] = 'reparse' }, 'human_ready_signal_reparse_point'),
        @('cancel dir rejected', { $script:signals = @{ $script:cancelPath = 'container' } }, 'human_ready_signal_not_leaf'),
        @('cancel reparse rejected', { $script:signals = @{ $script:cancelPath = 'reparse' } }, 'human_ready_signal_reparse_point')
    )) {
        Check "human-ready: $($c[0])" {
            Reset-Mode 'human'; & $c[1]; Expect-Rejected { Run-ModePipeline } $c[2]
            if ($script:calls.Count -ne 0 -or $summary.human_allow_verified) { throw 'Barrier leak' }
            if ($c[0] -ceq 'cancel wins over ready' -and ($script:checkedPaths -ccontains $script:readyPath)) { throw 'Checked ready before cancel' }
        }
    }

    # Human-allow prep, action, and audit negative tables
    foreach ($c in @(
        @('missing count', { $script:fx.Before.data.elements = @($script:fx.Before.data.elements[1]) }, 'target_callback_count_unavailable', 0),
        @('duplicate count', { $script:fx.Before.data.elements += ,$script:fx.Before.data.elements[0] }, 'target_callback_count_unavailable', 0),
        @('count source array', { $script:fx.Before.data.elements[0].source = @('a11y') }, 'target_callback_count_unavailable', 0),
        @('nonzero initial count', { $script:fx.Before = New-BenchSnap 1 }, 'human_allow_counter_not_zero_before', 0),
        @('missing button', { $script:fx.Before.data.elements = @($script:fx.Before.data.elements[0]) }, 'human_allow_button_not_unique', 0),
        @('OCR button rejected', { $script:fx.Before.data.elements[1].source = 'ocr' }, 'human_allow_button_not_unique', 0),
        @('array button text', { $script:fx.Before.data.elements[1].text = @('发送（仅本地计数）') }, 'human_allow_button_not_unique', 0),
        @('empty ref', { $script:fx.Before.data.elements[1].ref = '' }, 'human_allow_button_ref_missing', 0),
        @('wrong snapshot app', { $script:fx.Before.ctx.app = 'other.app' }, 'snapshot_foreground_changed', 0),
        @('snapshot fg unknown', { $script:fx.Before.ctx.foreground_known = $false }, 'human_allow_snapshot_foreground_unknown', 0),
        @('snapshot app array', { $script:fx.Before.ctx.app = @('dev.magina.testtarget') }, 'human_allow_snapshot_foreground_unknown', 0),
        @('truncated snapshot', { $script:fx.Before.data.truncated = $true }, 'human_allow_snapshot_truncated', 0),
        @('string truncated', { $script:fx.Before.data.truncated = 'False' }, 'human_allow_snapshot_truncated', 0),
        @('fg changed pre-snap', { $script:fx.FgApp = 'other.app' }, 'target_not_current_foreground', 0),
        @('no callback', { $script:fx.After = New-BenchSnap 0 }, 'human_allow_callback_count_not_one', 1),
        @('extra callbacks', { $script:fx.After = New-BenchSnap 2 }, 'human_allow_callback_count_not_one', 1),
        @('after count array', { $script:fx.After.data.elements[0].text = @('本地发送回调次数：1') }, 'target_callback_count_unavailable', 1),
        @('resp app changed', { $script:fx.HumanResp.ctx.app = 'other.app' }, 'human_allow_response_invalid', 1),
        @('resp done string', { $script:fx.HumanResp.data.done = 'True' }, 'human_allow_response_invalid', 1),
        @('denied', { $script:fx.HumanResp = [pscustomobject]@{ ok = $false; error = [pscustomobject]@{ code = 'E_BLOCKED' } } }, 'tool_failed_e_blocked', 1),
        @('timed out', { $script:fx.HumanResp = [pscustomobject]@{ ok = $false; error = [pscustomobject]@{ code = 'E_CONFIRM_TIMEOUT' } } }, 'tool_failed_e_confirm_timeout', 1),
        @('stale', { $script:fx.HumanResp = [pscustomobject]@{ ok = $false; error = [pscustomobject]@{ code = 'E_STALE_REF' } } }, 'tool_failed_e_stale_ref', 1),
        @('missing audit', { $script:fx.HumanAudit = @() }, 'human_allow_audit_missing_or_duplicate', 1),
        @('duplicate audit', { $script:fx.DupAudit = $true }, 'human_allow_audit_missing_or_duplicate', 1),
        @('invalid resp ID', { $script:fx.HumanResp.audit_id = 'invalid' }, 'human_allow_response_audit_id_invalid', 1),
        @('wrong audit ref', { $script:fx.HumanAudit[0].args.ref = 'node-2' }, 'human_allow_audit_call_mismatch', 1),
        @('audit ref array', { $script:fx.HumanAudit[0].args.ref = @('node-1') }, 'human_allow_audit_call_mismatch', 1),
        @('extra action audit', { $script:fx.ExtraAudit = $true }, 'human_allow_extra_action_audit', 1),
        @('note array', { $script:fx.HumanAudit[0].note = @($script:fx.HumanAudit[0].note) }, 'human_allow_audit_note_invalid', 1),
        @('notification channel', { $script:fx.HumanAudit[0].note = $script:fx.HumanAudit[0].note.Replace('decided_via=overlay','decided_via=notification') }, 'human_allow_decision_not_proven', 1),
        @('missing recheck', { $script:fx.HumanAudit[0].note = $script:fx.HumanAudit[0].note.Replace(';context=rechecked','') }, 'human_allow_decision_not_proven', 1),
        @('missing requested', { $script:fx.HumanAudit[0].note = $script:fx.HumanAudit[0].note.Replace(';confirmation=requested','') }, 'human_allow_decision_not_proven', 1),
        @('conflicting context', { $script:fx.HumanAudit[0].note += ';context=changed' }, 'human_allow_decision_not_proven', 1)
    )) {
        Check "human-allow: $($c[0])" {
            Reset-Mode 'human'; & $c[1]; Expect-Rejected { Run-ModePipeline } $c[2]
            if (@($script:calls | Where-Object Tool -CEQ 'ui_action').Count -ne $c[3] -or $summary.human_allow_verified) { throw 'Human allow invariant broken' }
        }
    }

    # R5 Failure positive + negative table
    Check 'r5-failure: absent receipt + single timeout receipt passes' {
        Reset-Mode 'r5fail'
        $empty = Read-BenchR5Receipts 'r5-receipts-before'
        if ($empty.Lines.Count -ne 0 -or $empty.Rows.Count -ne 0) { throw 'Absent receipt non-empty' }
        Run-ModePipeline
        if (-not $summary.r5_failure_verified -or @($script:calls | Where-Object Tool -CEQ 'intent_send').Count -ne 1 -or @($script:calls | Where-Object Tool -CEQ 'ui_action').Count -ne 0) { throw 'R5 failure mismatch' }
    }
    Check 'r5-failure: existing receipt prefix preserved' {
        Reset-Mode 'r5fail'; $script:fx.BeforeRaw = (New-BenchReceipt ('r5-' + ('e' * 32))) | ConvertTo-Json -Compress; Run-ModePipeline
    }
    foreach ($c in @(
        @('target already fg', { $script:fx.FgApp = 'dev.magina.testtarget' }, 'r5_failure_baseline_not_gateway'),
        @('unknown fg', { $script:fx.FgKnown = $false }, 'r5_failure_baseline_not_gateway'),
        @('malformed receipt', { $script:fx.AfterRaw = '{bad' }, 'r5_local_receipt_invalid_json'),
        @('duplicate receipt', { $script:fx.DupReceipt = $true }, 'r5_failure_receipt_increment_not_one'),
        @('history changed', { $script:fx.BeforeRaw = (New-BenchReceipt ('r5-' + ('e' * 32))) | ConvertTo-Json -Compress; $script:fx.HistChanged = $true }, 'r5_failure_receipt_history_changed'),
        @('wrong nonce', { $script:fx.ReceiptMut = { param($r) $r.nonce = 'r5-' + ('f' * 32) } }, 'r5_failure_receipt_nonce_mismatch'),
        @('array source', { $script:fx.ReceiptMut = { param($r) $r.source = @('test_target_onCreate') } }, 'r5_local_receipt_invalid'),
        @('receipt late', { $script:fx.ReceiptMut = { param($r) $r.received_elapsed_realtime_ms = 5000 } }, 'r5_failure_receipt_outside_call'),
        @('pid changed', { $script:fx.GwAfter = '1235' }, 'r5_failure_process_changed'),
        @('normal landing resp', { $script:fx.RespMut = { param($r) $r.ok = $true } }, 'r5_failure_expected_error_not_observed'),
        @('error code array', { $script:fx.RespMut = { param($r) $r.error.code = @('E_VERIFY_FAIL') } }, 'r5_failure_expected_error_not_observed'),
        @('positive poll', { $script:fx.AuditMut = { param($a) Set-ObsKey $a[0] poll 'hit' } }, 'intent_observation_invalid'),
        @('wrong obs pid', { $script:fx.AuditMut = { param($a) Set-ObsKey $a[0] pid 1235 } }, 'intent_observation_invalid'),
        @('duplicate audit', { $script:fx.DupAudit = $true }, 'r5_failure_audit_missing_or_duplicate'),
        @('second intent audit', { $script:fx.ExtraAudit = $true }, 'r5_failure_audit_call_mismatch'),
        @('array audit URI', { $script:fx.AuditMut = { param($a) $a[0].args.uri = @($a[0].args.uri) } }, 'r5_failure_audit_call_mismatch')
    )) {
        Check "r5-failure: $($c[0])" {
            Reset-Mode 'r5fail'; & $c[1]; Expect-Rejected { Run-ModePipeline } $c[2]
            if (@($script:calls | Where-Object Tool -CEQ 'intent_send').Count -gt 1) { throw 'R5 retried' }
        }
    }

    # Stale Allow positive + negative table
    Check 'stale-allow: single route + click, live bg instance unchanged, stale audit verified' {
        Reset-Mode 'stale'; Run-ModePipeline
        if (-not $summary.stale_allow_verified -or -not $summary.stale_target_callback_zero_verified -or $summary.callback_count_after -ne 0 -or
            @($script:calls | Where-Object Tool -CEQ 'intent_send').Count -ne 1 -or @($script:calls | Where-Object Tool -CEQ 'ui_action').Count -ne 1 -or
            @($script:calls | Where-Object Tool -CEQ 'ui_snapshot').Count -ne 1 -or $script:control.Count -ne 8) { throw 'Stale flow invalid' }
    }
    foreach ($c in @(
        @('nonzero callback', { $script:fx.CntAfterMut = { param($r) $r.callback_count = 1 } }, 'stale_counter_invalid_or_nonzero'),
        @('counter array', { $script:fx.CntAfterMut = { param($r) $r.callback_count = @(0) } }, 'stale_counter_invalid_or_nonzero'),
        @('activity replaced', { $script:fx.CntAfterMut = { param($r) $r.activity_instance = '12345678-1234-4234-8234-123456789abe' } }, 'stale_target_instance_changed'),
        @('page reset', { $script:fx.CntAfterMut = { param($r) $r.page_generation = 4 } }, 'stale_target_instance_changed'),
        @('target died', { $script:fx.TargetAfter = '' }, 'stale_process_changed'),
        @('gateway restarted', { $script:fx.GwAfter = '1235' }, 'stale_process_changed'),
        @('old generation time', { $script:fx.CntBeforeMut = { param($r) $r.page_generated_elapsed_realtime_ms = 10 }; $script:fx.CntAfterMut = $script:fx.CntBeforeMut }, 'stale_counter_outside_route'),
        @('home failed', { $script:fx.RespMut = { param($r) $r.error.code = 'E_CHANNEL_DOWN' } }, 'stale_expected_error_not_observed'),
        @('error code array', { $script:fx.RespMut = { param($r) $r.error.code = @('E_STALE_REF') } }, 'stale_expected_error_not_observed'),
        @('state wrong nonce', { $script:fx.StateMut = { param($s) $s.nonce = 'other' } }, 'stale_confirmation_binding_invalid'),
        @('state card invisible', { $script:fx.StateMut = { param($s) $s.card_visible = $false } }, 'stale_confirmation_binding_invalid'),
        @('state notification', { $script:fx.StateMut = { param($s) $s.decided_via = 'notification' } }, 'stale_confirmation_binding_invalid'),
        @('state expired time', { $script:fx.StateMut = { param($s) $s.time = '2000-01-01T00:00:00Z' } }, 'stale_confirmation_time_invalid'),
        @('state file mismatch', { $script:fx.StateMut = { param($s) $s.evidence_file = 'confirmation-other.png' } }, 'stale_confirmation_binding_invalid'),
        @('duplicate click audit', { $script:fx.DupAudit = $true }, 'stale_audit_missing_or_duplicate'),
        @('second click audit', { $script:fx.ExtraAudit = $true }, 'stale_audit_call_mismatch'),
        @('audit wrong ref', { $script:fx.AuditMut = { param($a) $a[1].args.ref = 'wrong' } }, 'stale_audit_call_mismatch'),
        @('audit no recheck', { $script:fx.AuditMut = { param($a) $a[1].note = 'confirmation=requested;confirmation=allowed;decided_via=overlay' } }, 'stale_audit_decision_not_proven'),
        @('route obs missing', { $script:fx.AuditMut = { param($a) $a[0].note = '' } }, 'intent_observation_missing_or_duplicate'),
        @('route audit URI array', { $script:fx.AuditMut = { param($a) $a[0].args.uri = @($a[0].args.uri) } }, 'stale_route_audit_invalid')
    )) {
        Check "stale-allow: $($c[0])" {
            Reset-Mode 'stale'; & $c[1]; Expect-Rejected { Run-ModePipeline } $c[2]
            if (@($script:calls | Where-Object Tool -CEQ 'ui_action').Count -gt 1 -or @($script:calls | Where-Object Tool -CEQ 'intent_send').Count -gt 1) { throw 'Stale retried' }
        }
    }

    # ==================== 4. Emulator Visibility & Real CLI Conflict Gates ====================
    foreach ($vis in @($false, $true)) {
        Check "emulator arguments visible=$vis" {
            $a = Get-BenchEmulatorArguments 'fixture-avd' 5580 $vis
            if (($a -ccontains '-no-window') -eq $vis -or -not ($a -ccontains '-no-snapshot') -or -not ($a -ccontains '5580,5581')) { throw 'Bad emulator args' }
        }
    }
    foreach ($c in @(
        @(@('-ImeProbe','-R5ObservationOnly'), 'r5_observation_and_ime_probe_conflict', 'r5_observation_only'),
        @(@('-HumanAllowProbe','-ImeProbe'), 'human_allow_mode_conflict', 'human_allow_only'),
        @(@('-HumanAllowProbe','-R5ObservationOnly'), 'human_allow_mode_conflict', 'human_allow_only'),
        @(@('-R5FailureProbe','-HumanAllowProbe'), 'negative_probe_mode_conflict', 'r5_failure_only'),
        @(@('-StaleAllowProbe','-ImeProbe'), 'negative_probe_mode_conflict', 'stale_allow_only'),
        @(@('-R5FailureProbe','-StaleAllowProbe'), 'negative_probe_mode_conflict', 'r5_failure_only')
    )) {
        Check "CLI conflict: $($c[0] -join '+')" {
            $outDir = Join-Path $startupRoot ('cli-' + [guid]::NewGuid().ToString('N')); $miss = Join-Path $outDir 'absent'
            $cliArgs = @('-NoProfile','-File',$driver,'-SdkRoot',$miss,'-AvdManagerPath',$miss,'-JavaHome',$miss,'-ApkSignerPath',$miss,'-GatewayApk',$miss,'-TargetApk',$miss,'-ExpectedSourceSha',('a'*40),'-ExpectedGatewaySha256',('b'*64),'-ExpectedTargetSha256',('c'*64),'-OutputDirectory',$outDir,'-Run') + $c[0]
            & $pwsh @cliArgs | Out-Null
            if ($LASTEXITCODE -ne 1) { throw 'Conflict did not exit 1' }
            $rc = Get-Content -LiteralPath (Join-Path $outDir 'summary.json') -Raw | ConvertFrom-Json
            if ($rc.failure_reason -cne $c[1] -or $rc.verification_scope -cne $c[2] -or $rc.production_execution_grant -cne $false -or @(Get-ChildItem -LiteralPath $outDir -Filter '*.stdout.txt').Count -ne 0) { throw "Invalid conflict receipt: $($rc.failure_reason)" }
        }
    }
} finally {
    foreach ($r in $script:scratchRoots) { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue }
}
Write-Host "local-testbench-offline: $script:passed passed; no SDK/ADB/network/runtime executed"
