#Requires -Version 7

# 设备选择、APK 与设置只在持有 dispatch 租约时读取；仅留在内存。

function Invoke-LandscapeDeviceCommand {
    param($Device, [Parameter(Mandatory)][string[]]$Arguments, [Parameter(Mandatory)][string]$Operation)
    $res = Invoke-GatewayAdbCommand -AdbCommand $Device.AdbPath -Serial $Device.Serial -Arguments $Arguments
    if ($res.ExitCode -ne 0) { throw "$Operation 失败（exit=$($res.ExitCode)）：$($res.Combined.Trim())" }
    return $res.Stdout
}

function Read-LandscapeBaseline {
    param($Device, [string]$AdbCommand)
    $baseline = [ordered]@{}
    foreach ($key in @('default_input_method','enabled_input_methods','enabled_accessibility_services','accessibility_enabled')) {
        $v = (Invoke-LandscapeDeviceCommand -Device $Device -Arguments @('shell','settings','--user','0','get','secure',$key) -Operation "读取 $key").Trim()
        if ([string]::IsNullOrEmpty($v) -or $v -match '[\r\n]') { throw "无法核对 $key。" }
        $baseline[$key] = $v
    }
    $baseline.Service = Get-GatewayForegroundServiceState -AdbCommand $AdbCommand
    $port = Get-GatewayPreflightPort
    $fwd = Invoke-LandscapeDeviceCommand -Device $Device -Arguments @('forward','--list') -Operation '读取网关端口映射'
    $baseline.Forward = @($fwd -split '\r?\n' | Where-Object { $_ -match "^\S+\s+tcp:$port\s+" }) -join "`n"
    return $baseline
}

function Get-LandscapeStartBaseline {
    param($Device, [string]$AdbCommand, [string]$ExpectedGatewaySha256)
    $single = Resolve-GatewayAdbDeviceTarget -AdbCommand $Device.AdbPath
    if (-not $single.Ok) { throw "横屏就位要求恰好一台已授权 adb 设备（$($single.Message)）。" }
    if ($single.Serial -cne $Device.Serial) { throw '已连接设备与本轮授权序列号不符。' }
    if ((Invoke-LandscapeDeviceCommand -Device $Device -Arguments @('shell','getprop','ro.product.model') -Operation '读取设备型号').Trim() -cne 'PA2553') {
        throw '设备型号不匹配 PA2553。'
    }
    if ((Invoke-LandscapeDeviceCommand -Device $Device -Arguments @('shell','am','get-current-user') -Operation '核对活动用户').Trim() -cne '0') {
        throw '无法核实当前活动用户为测试用户 0。'
    }
    $policy = Invoke-LandscapeDeviceCommand -Device $Device -Arguments @('shell','dumpsys','window','policy') -Operation '读取锁屏状态'
    foreach ($field in @('showing','inputRestricted')) {
        $ms = [regex]::Matches($policy, "(?m)^[ \t]*${field}=([^\s]+)[ \t]*\r?$")
        if ($ms.Count -ne 1 -or $ms[0].Groups[1].Value -cne 'false') { throw '设备已锁屏或无法核实解锁状态。' }
    }
    $pkg = (Invoke-LandscapeDeviceCommand -Device $Device -Arguments @('shell','pm','path','dev.magina.gateway') -Operation '读取在机网关路径').Trim()
    if ($pkg -cnotmatch '\Apackage:(/data/app/[a-zA-Z0-9_/=+~.-]+/base\.apk)\z') { throw '无法核实唯一的在机网关 base APK。' }
    $digest = (Invoke-LandscapeDeviceCommand -Device $Device -Arguments @('shell','sha256sum',$Matches[1]) -Operation '核对在机网关摘要').Trim()
    if ($digest -notmatch '\A([0-9a-f]{64})\s+' -or $Matches[1] -ine $ExpectedGatewaySha256) { throw '在机网关 APK SHA-256 与本轮候选不符。' }
    $baseline = Read-LandscapeBaseline -Device $Device -AdbCommand $AdbCommand
    if ($baseline.Service -notin @('absent','foreground')) { throw '网关服务基线不确定。' }
    return $baseline
}

function Test-LandscapeChatFocus {
    param([string]$Windows)
    $focus = [regex]::Matches($Windows, '(?m)^[ \t]*mCurrentFocus=([^\r\n]*)')
    $ime = [regex]::Matches($Windows, '(?m)^[ \t]*imeInputTarget in display#\s*0\s+([^\r\n]*)')
    if ($focus.Count -ne 1 -or $ime.Count -ne 1) { return $false }
    $rx = '^Window\{([\da-fA-F]+) u0 com\.tencent\.mm/(?:com\.tencent\.mm)?\.(?:[\w]+\.)*ChattingUI(?=[ }])'
    $f = [regex]::Match($focus[0].Groups[1].Value, $rx); $i = [regex]::Match($ime[0].Groups[1].Value, $rx)
    return $f.Success -and $i.Success -and $f.Groups[1].Value -ceq $i.Groups[1].Value
}

function Get-LandscapeProp {
    param([AllowNull()]$O, [string]$K)
    if ($null -eq $O) { return $null }
    if ($O -is [Collections.IDictionary]) { return $(if ($O.Contains($K)) { $O[$K] } else { $null }) }
    $p = $O.PSObject.Properties[$K]; if ($null -eq $p) { return $null }; return $p.Value
}

function Test-LandscapeObj($V) { $null -ne $V -and ($V -is [Collections.IDictionary] -or ($V -is [psobject] -and $V -isnot [array] -and $V -isnot [string] -and -not $V.GetType().IsValueType)) }
function Test-LandscapeInt($V) { ($V -is [int]) -or ($V -is [long]) }
function Test-LandscapeNum($V) {
    if ($V -isnot [int] -and $V -isnot [long] -and $V -isnot [double] -and $V -isnot [float] -and $V -isnot [decimal]) { return $false }
    $d = [double]$V; return -not [double]::IsNaN($d) -and -not [double]::IsInfinity($d)
}

function Test-LandscapeRectangle {
    param($Box, $Within)
    if ($Box -isnot [array] -or $Box.Count -ne 4) { return $false }
    foreach ($v in $Box) { if (-not (Test-LandscapeInt $v) -or $v -lt 0 -or $v -gt [int]::MaxValue) { return $false } }
    if ($Box[2] -le $Box[0] -or $Box[3] -le $Box[1]) { return $false }
    return $null -eq $Within -or ($Box[0] -ge $Within[0] -and $Box[1] -ge $Within[1] -and $Box[2] -le $Within[2] -and $Box[3] -le $Within[3])
}

function Test-LandscapeAnchorFocusMeta($Data, $RightWin, $Box) {
    $winId = Get-LandscapeProp $Data 'focused_input_window_id'; $b = Get-LandscapeProp $Data 'focused_input_bounds'
    return (Get-LandscapeProp $Data 'focused_identity_source') -ceq 'ime_cursor_anchor' -and
        $null -eq (Get-LandscapeProp $Data 'focused_input_id') -and (Test-LandscapeInt $winId) -and $winId -eq $RightWin.id -and
        (Get-LandscapeProp $Data 'focused_input_pane') -ceq 'right' -and (Test-LandscapeRectangle $b $RightWin.bounds) -and
        ($b -join ',') -ceq ($Box -join ',')
}

function Test-LandscapeEditorReceipt {
    param([AllowEmptyCollection()][object[]]$Calls)
    $reads = @{}; $kbCall = $null; $notFoundEnv = $null
    foreach ($call in $Calls) {
        if ($call.Server -cne 'gateway') { return $false }
        switch -CaseSensitive ($call.Name) {
            'foreground_app' { if ($call.Outcome -cne 'success') { return $false }; $reads.foreground = $call.ResultEnvelope }
            'keyboard_state' { if ($call.Outcome -cne 'success') { return $false }; $reads.keyboard = $call.ResultEnvelope; $kbCall = $call }
            'ui_find' {
                if (Get-LandscapeProp $call.Input 'scroll_search') { return $false }
                $txt = Get-LandscapeProp $call.Input 'text'; $role = Get-LandscapeProp $call.Input 'role'; $desc = Get-LandscapeProp $call.Input 'desc'
                if ($txt -ceq '文件传输助手' -and -not $role -and -not $desc) { if ($call.Outcome -cne 'success') { return $false }; $reads.title = $call.ResultEnvelope }
                elseif ($txt -ceq '可按住转文字' -and -not $role -and -not $desc) { if ($call.Outcome -cne 'success') { return $false }; $reads.hint = $call.ResultEnvelope }
                elseif ($role -ceq 'input' -and -not $txt -and -not $desc) {
                    if ($call.Outcome -ceq 'success') { $reads.editor = $call.ResultEnvelope; $notFoundEnv = $null }
                    elseif ($call.Outcome -ceq 'gateway-tool-failure' -and (Test-LandscapeObj $call.ResultEnvelope) -and
                        (Get-LandscapeProp $call.ResultEnvelope 'ok') -is [bool] -and -not (Get-LandscapeProp $call.ResultEnvelope 'ok') -and
                        $null -eq (Get-LandscapeProp $call.ResultEnvelope 'data') -and
                        (Test-LandscapeObj (Get-LandscapeProp $call.ResultEnvelope 'error')) -and
                        (Get-LandscapeProp (Get-LandscapeProp $call.ResultEnvelope 'error') 'code') -ceq 'E_NOT_FOUND') {
                        [void]$reads.Remove('editor'); $notFoundEnv = $call.ResultEnvelope
                    } else { return $false }
                } else { return $false }
            }
            { $_ -cin @('app_launch','ui_action') } {
                if ($call.Outcome -cne 'success' -or
                    ($call.Name -ceq 'app_launch' -and (Get-LandscapeProp $call.Input 'name') -cne 'com.tencent.mm') -or
                    ($call.Name -ceq 'ui_action' -and (Get-LandscapeProp $call.Input 'action') -cne 'click')) { return $false }
                $reads.Clear(); $kbCall = $null; $notFoundEnv = $null
            }
            default { return $false }
        }
    }
    if (-not $reads.ContainsKey('foreground') -or -not $reads.ContainsKey('title') -or -not $reads.ContainsKey('keyboard')) { return $false }
    $hasEd = $reads.ContainsKey('editor')
    $fg = $reads.foreground.data; $ti = $reads.title.data; $ed = if ($hasEd) { $reads.editor.data } else { $null }; $kb = $reads.keyboard.data
    $rev = $fg.revision
    if (-not (Test-LandscapeInt $rev) -or $rev -lt 0 -or $fg.package -cne 'com.tencent.mm' -or $fg.window_topology -cne 'same_app_multi' -or
        $fg.foreground_known -isnot [bool] -or -not $fg.foreground_known -or $kb.visible -isnot [bool] -or -not (Test-LandscapeInt $kb.height)) { return $false }

    $envs = [Collections.Generic.List[object]]::new(); foreach ($r in $reads.Values) { $envs.Add($r) }
    if ($null -ne $notFoundEnv) { $envs.Add($notFoundEnv) }
    $auditIds = [Collections.Generic.HashSet[string]]::new()
    foreach ($e in $envs) {
        $ctx = Get-LandscapeProp $e 'ctx'; $ck = Get-LandscapeProp $ctx 'keyboard'; $aid = Get-LandscapeProp $e 'audit_id'
        if (-not (Test-LandscapeInt (Get-LandscapeProp $ctx 'revision')) -or (Get-LandscapeProp $ctx 'revision') -ne $rev -or
            (Get-LandscapeProp $ctx 'app') -cne 'com.tencent.mm' -or (Get-LandscapeProp $ctx 'window_topology') -cne 'same_app_multi' -or
            (Get-LandscapeProp $ctx 'foreground_known') -isnot [bool] -or -not (Get-LandscapeProp $ctx 'foreground_known') -or
            (Get-LandscapeProp $ck 'visible') -isnot [bool] -or (Get-LandscapeProp $ck 'visible') -ne $kb.visible -or
            $null -eq (Get-LandscapeProp $ck 'height') -or (Get-LandscapeProp $ck 'height') -ne $kb.height -or
            [string]::IsNullOrWhiteSpace($aid) -or -not $auditIds.Add($aid)) { return $false }
    }

    $screen = @(0, 0, $ti.screen_width, $ti.screen_height)
    if (-not (Test-LandscapeRectangle $screen) -or $screen[2] -le $screen[3]) { return $false }
    if ($hasEd -and ($ed.screen_width -ne $screen[2] -or $ed.screen_height -ne $screen[3])) { return $false }
    $apps = @($fg.windows | Where-Object type -CEQ 'application')
    if ($apps.Count -ne 2) { return $false }
    foreach ($a in $apps) {
        if ($a.root_package -cne 'com.tencent.mm' -or -not (Test-LandscapeInt $a.id) -or $a.id -lt 0 -or
            $a.active -isnot [bool] -or $a.focused -isnot [bool] -or -not (Test-LandscapeRectangle $a.bounds)) { return $false }
    }
    $left, $right = $apps | Sort-Object { $_.bounds[0] }
    $id = $fg.selected_window_id
    if ($null -eq $id -or $right.id -ne $id -or $left.id -eq $id -or $left.active -or $left.focused -or -not $right.active -or -not $right.focused -or
        $left.bounds[2] -gt $right.bounds[0] -or [Math]::Max($left.bounds[1],$right.bounds[1]) -ge [Math]::Min($left.bounds[3],$right.bounds[3])) { return $false }
    $usableBottom = [Math]::Min($right.bounds[3], $screen[3])
    $ime = @($fg.windows | Where-Object type -CEQ 'input_method')
    if ($kb.visible) {
        if ($ime.Count -ne 1 -or -not (Test-LandscapeRectangle $ime[0].bounds)) { return $false }
        $k = $ime[0].bounds
        if ($k[3] - $k[1] -ne $kb.height -or $k[0] -gt $right.bounds[0] -or $k[2] -lt $right.bounds[2] -or $k[3] -lt $usableBottom -or $k[1] -ge $screen[3]) { return $false }
        $usableBottom = [Math]::Min($usableBottom, $k[1])
    } elseif ($ime.Count -ne 0 -or $kb.height -ne 0) { return $false }

    $allMatches = @($ti.matches) + @(if ($hasEd) { $ed.matches })
    foreach ($m in $allMatches) {
        $pane = if ($m.pane -ceq 'left') { $left } elseif ($m.pane -ceq 'right') { $right } else { return $false }
        if ($null -eq $m.window_id -or $m.window_id -ne $pane.id -or -not (Test-LandscapeRectangle $m.bounds $pane.bounds)) { return $false }
    }
    $titles = @($ti.matches | Where-Object { $_.pane -ceq 'right' -and $_.text -ceq '文件传输助手' })
    if ($titles.Count -ne 1) { return $false }
    $height = $usableBottom - $right.bounds[1]
    if (-not (Test-LandscapeRectangle $titles[0].bounds $screen) -or $titles[0].bounds[3] -gt $right.bounds[1] + $height / 5) { return $false }

    $inputs = @(if ($hasEd) { $ed.matches | Where-Object { $_.pane -ceq 'right' } })
    if ($inputs.Count -gt 1) { return $false }
    if ($inputs.Count -eq 1) {
        $n = $inputs[0]; $box = $n.bounds
        if (-not (Test-LandscapeRectangle $box $screen) -or $box[1] -lt $usableBottom - $height / 5 -or $box[3] -gt $usableBottom -or
            $usableBottom - $box[3] -gt $box[3] - $box[1] -or $n.role -cne 'input' -or $n.source -cnotin @('a11y','fused') -or
            $n.flags -cnotmatch 'E' -or $n.flags -cnotmatch 'F' -or $n.flags -cmatch 'x' -or
            -not (Test-LandscapeRectangle $ed.focused_input_bounds) -or ($ed.focused_input_bounds -join ',') -cne ($box -join ',')) { return $false }
        $ident = $ed.focused_input_id -split '\|'
        return $ident.Count -eq 5 -and $ident[0] -ceq [string]$id -and $ident[3] -ceq 'com.tencent.mm' -and $ident[4] -ceq ($box -join ',')
    }

    # 分支 2：IME CursorAnchorInfo 严格归属与交叉核验
    $probeArg = Get-LandscapeProp $kbCall.Input 'probe_cursor_anchor'
    $anchor = Get-LandscapeProp $kb 'ime_cursor_anchor'; $diag = Get-LandscapeProp $kb 'ime_editor_contract_diag'
    if ($probeArg -isnot [bool] -or -not $probeArg -or -not (Test-LandscapeObj $anchor) -or
        -not [string]::IsNullOrEmpty([string](Get-LandscapeProp $kb 'ime_cursor_anchor_reason')) -or -not (Test-LandscapeObj $diag) -or
        (Get-LandscapeProp $diag 'contract_present') -isnot [bool] -or -not (Get-LandscapeProp $diag 'contract_present') -or
        (Get-LandscapeProp $diag 'input_type_is_null') -isnot [bool] -or (Get-LandscapeProp $diag 'input_type_is_null')) { return $false }

    $aWinId = Get-LandscapeProp $anchor 'window_id'; $aWinB = Get-LandscapeProp $anchor 'window_bounds'
    $sp = Get-LandscapeProp $anchor 'same_package_window_count'; $ta = Get-LandscapeProp $anchor 'total_app_window_count'
    $mat = Get-LandscapeProp $anchor 'matrix_is_identity'; $sid = Get-LandscapeProp $anchor 'session_id'
    $sgen = Get-LandscapeProp $anchor 'session_generation'; $rm = Get-LandscapeProp $anchor 'request_mode'
    if ((Get-LandscapeProp $anchor 'pane') -cne 'right' -or -not (Test-LandscapeInt $aWinId) -or $aWinId -ne $right.id -or
        -not (Test-LandscapeRectangle $aWinB) -or ($aWinB -join ',') -cne ($right.bounds -join ',') -or
        -not (Test-LandscapeInt $sp) -or $sp -ne 2 -or -not (Test-LandscapeInt $ta) -or $ta -ne 2 -or
        $mat -isnot [bool] -or $mat -or $sid -isnot [string] -or [string]::IsNullOrWhiteSpace($sid) -or
        -not (Test-LandscapeInt $sgen) -or $sgen -lt 1 -or $rm -isnot [string] -or [string]::IsNullOrWhiteSpace($rm)) { return $false }

    $eb = Get-LandscapeProp $anchor 'editor_bounds'
    if (-not (Test-LandscapeObj $eb)) { return $false }
    $coords = @('left','top','right','bottom') | ForEach-Object { Get-LandscapeProp $eb $_ }
    foreach ($v in $coords) { if (-not (Test-LandscapeNum $v) -or [double]$v -lt 0 -or [double]$v -gt [int]::MaxValue) { return $false } }
    $dl = [double]$coords[0]; $dt = [double]$coords[1]; $dr = [double]$coords[2]; $db = [double]$coords[3]
    if ($dr -le $dl -or $db -le $dt -or $dl -lt $right.bounds[0] -or $dt -lt $right.bounds[1] -or $dr -gt $right.bounds[2] -or $db -gt $right.bounds[3] -or
        $dl -lt $screen[0] -or $dt -lt $screen[1] -or $dr -gt $screen[2] -or $db -gt $screen[3]) { return $false }
    $box = @([long][Math]::Floor($dl + 0.5), [long][Math]::Floor($dt + 0.5), [long][Math]::Floor($dr + 0.5), [long][Math]::Floor($db + 0.5))
    if (-not (Test-LandscapeRectangle $box $right.bounds) -or -not (Test-LandscapeRectangle $box $screen) -or
        $box[1] -lt $usableBottom - $height / 5 -or $box[3] -gt $usableBottom -or $usableBottom - $box[3] -gt $box[3] - $box[1]) { return $false }

    $mk = Get-LandscapeProp $anchor 'insertion_marker'
    if ($null -ne $mk) {
        $inBox = { param($x,$y) (Test-LandscapeNum $x) -and (Test-LandscapeNum $y) -and [double]$x -ge $box[0] -and [double]$x -le $box[2] -and [double]$y -ge $box[1] -and [double]$y -le $box[3] }
        $bx = Get-LandscapeProp $mk 'baseline_x'; $by = Get-LandscapeProp $mk 'baseline_y'
        if (-not (Test-LandscapeObj $mk) -or (Get-LandscapeProp $mk 'visibility') -cne 'visible' -or
            -not (& $inBox (Get-LandscapeProp $mk 'top_x') (Get-LandscapeProp $mk 'top_y')) -or
            -not (& $inBox (Get-LandscapeProp $mk 'bottom_x') (Get-LandscapeProp $mk 'bottom_y')) -or
            [double](Get-LandscapeProp $mk 'top_y') -gt [double](Get-LandscapeProp $mk 'bottom_y') -or
            (($null -eq $bx) -xor ($null -eq $by)) -or ($null -ne $bx -and -not (& $inBox $bx $by))) { return $false }
    }
    if (-not (Test-LandscapeAnchorFocusMeta $ti $right $box)) { return $false }
    if ($hasEd -and -not (Test-LandscapeAnchorFocusMeta $ed $right $box)) { return $false }
    return $true
}

function Complete-LandscapePreparation {
    param(
        $Device, [string]$AdbCommand, $Baseline, $PreflightState,
        [switch]$RequireChatFocus, [int]$A11yRestoreSettleMs = 500, [int]$A11yRestoreMaxAttempts = 3
    )
    $problems = @()
    try { Stop-GatewayPreflightOwnedResources -State $PreflightState -AdbCommand $AdbCommand }
    catch { $problems += '网关预检资源清理失败' }
    try {
        $cur = Read-LandscapeBaseline -Device $Device -AdbCommand $AdbCommand
        if ($Baseline.Service -eq 'absent' -and $cur.Service -ne 'absent') {
            foreach ($s in 1..3) {
                Start-Sleep -Milliseconds 350; $prev = $cur.Service
                $cur.Service = Get-GatewayForegroundServiceState -AdbCommand $AdbCommand
                if ($cur.Service -eq 'absent' -or ($prev -eq 'unknown' -and $cur.Service -eq 'unknown')) { break }
            }
        }
        $svcDrift = $Baseline['enabled_accessibility_services'] -cne $cur['enabled_accessibility_services']
        $enValid = ($Baseline['accessibility_enabled'] -in @('0','1')) -or ($cur['accessibility_enabled'] -in @('0','1'))
        if ($svcDrift -or ($enValid -and $Baseline['accessibility_enabled'] -cne $cur['accessibility_enabled'])) {
            $tEn = if ($Baseline['accessibility_enabled'] -in @('0','1')) { $Baseline['accessibility_enabled'] } else { $null }
            [void](Restore-AccessibilityServicesBaseline -AdbCommand $AdbCommand -TargetServicesRaw $Baseline['enabled_accessibility_services'] `
                -TargetEnabled $tEn -UserZero -SettleDelayMs $A11yRestoreSettleMs -MaxAttempts $A11yRestoreMaxAttempts)
            $re = Read-LandscapeBaseline -Device $Device -AdbCommand $AdbCommand
            $cur['enabled_accessibility_services'] = $re['enabled_accessibility_services']
            $cur['accessibility_enabled'] = $re['accessibility_enabled']
        }
        foreach ($k in $Baseline.Keys) { if ($Baseline[$k] -cne $cur[$k]) { $problems += "基线变化 $k" } }
    } catch { $problems += $_.Exception.Message }
    if ($RequireChatFocus) {
        try {
            $win = Invoke-LandscapeDeviceCommand -Device $Device -Arguments @('shell','dumpsys','window') -Operation '复核会话输入目标'
            if (-not (Test-LandscapeChatFocus $win)) { $problems += '系统焦点与输入法目标未同时绑定同一微信 ChattingUI 窗口' }
        } catch { $problems += $_.Exception.Message }
    }
    return ($problems -join ' / ')
}
