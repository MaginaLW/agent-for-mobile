#Requires -Version 7.5

$script:WeChatSelfRecipient = '文件传输助手'
Set-StrictMode -Version 3.0

if (-not (Get-Command Assert-GatewayValidSerial -CommandType Function -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'dispatch-profile.ps1')
}

function Format-WeChatRecipientSummary {
    param([Parameter(Mandatory)][string]$Recipient)
    if ($Recipient -ceq $script:WeChatSelfRecipient) { return $script:WeChatSelfRecipient }
    return "[NON-SELF-LEN=$($Recipient.Length)]"
}

function ConvertTo-WeChatDesensitizedText {
    param(
        [AllowNull()][AllowEmptyString()][string]$Text,
        [AllowNull()][AllowEmptyString()][string]$SecretMessage = '',
        [AllowNull()][AllowEmptyString()][string]$SecretRecipient = '',
        [int]$MaxLength = 0
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $clean = $Text.Replace("`r`n", "`n").Replace("`r", "`n")
    if (-not [string]::IsNullOrEmpty($SecretMessage)) {
        $ns = $SecretMessage.Replace("`r`n", "`n").Replace("`r", "`n")
        $tag = "[REDACTED-LEN=$($ns.Length)]"
        $jl = ConvertTo-Json -InputObject $ns -Compress
        if ($jl.Length -ge 2) {
            $clean = $clean.Replace($jl, $tag)
            $ji = $jl.Substring(1, $jl.Length - 2)
            if ($ji.Length -ge 2 -and $ji -cne $ns) { $clean = $clean.Replace($ji, $tag) }
        }
        if ($ns.Length -ge 3) { $clean = $clean.Replace($ns, $tag) }
        else { $clean = [regex]::Replace($clean, '(?<![A-Za-z0-9_])' + [regex]::Escape($ns) + '(?![A-Za-z0-9_])', [Text.RegularExpressions.MatchEvaluator]{ param($m) $tag }) }
        if ($ns.Contains("`n")) {
            foreach ($p in ($ns -split "`n")) { $pt = $p.Trim(); if ($pt.Length -ge 4) { $clean = $clean.Replace($pt, $tag) } }
        }
    }
    if (-not [string]::IsNullOrEmpty($SecretRecipient) -and $SecretRecipient -cne $script:WeChatSelfRecipient) {
        $rTag = Format-WeChatRecipientSummary -Recipient $SecretRecipient
        $clean = $clean.Replace((ConvertTo-Json -InputObject $SecretRecipient -Compress), $rTag).Replace($SecretRecipient, $rTag)
    }
    $clean = ConvertTo-GatewayRedactedEndpointText -Text $clean
    return ConvertTo-CommonDesensitizedText -Text $clean -MaxLength $MaxLength
}

function Assert-WeChatSafeRecipient {
    param([AllowNull()][AllowEmptyString()][string]$Recipient)
    if ([string]::IsNullOrWhiteSpace($Recipient)) { throw '收件人（-Recipient）不能为空白。' }
    if ($Recipient -match '[\r\n\0\x01-\x1F\x7F\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]') { throw '收件人（-Recipient）不得包含换行、控制字符或不可见格式控制符。' }
    $t = $Recipient.Trim()
    if ($t.Length -lt 1 -or $t.Length -gt 40) { throw "收件人（-Recipient）长度必须在 1..40 字符范围内（当前 $($t.Length)）。" }
    if ($t -match '\[[^\]]*\]|(?i)AWAIT_CONFIRM') { throw '收件人（-Recipient）不得包含方括号控制指令或 AWAIT_CONFIRM 注入标记。' }
    if ($t -match '\{\{|\}\}|(?i)<!--\s*dispatch:|结果[：:]') { throw '收件人（-Recipient）不得包含模板占位符、派单注释或终态指令关键字。' }
    return $t
}

function Assert-WeChatSafeMessage {
    param([AllowNull()][AllowEmptyString()][string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { throw 'send-text 模式必须提供非空消息正文（-Message）。' }
    $n = $Message.Replace("`r`n", "`n")
    if ($n -match '[\r\x00-\x09\x0B-\x1F\x7F\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]') { throw '消息正文（-Message）不得包含 NUL、孤立回车、控制字符或不可见格式控制符。' }
    if ($n.Length -lt 1 -or $n.Length -gt 500) { throw "消息正文（-Message）长度必须在 1..500 字符范围内（当前 $($n.Length)）。" }
    if ($n.StartsWith("`n", [StringComparison]::Ordinal) -or $n.EndsWith("`n", [StringComparison]::Ordinal) -or $n -match "\n[ \t]*\n") { throw '消息正文（-Message）仅允许单层换行，禁止首尾换行或空行分段。' }
    if ($n -match '(?i)\[\s*AWAIT_CONFIRM\s*\]') { throw '消息正文（-Message）包含禁止的暂停控制指令 [AWAIT_CONFIRM]。' }
    if ($n -match '(?m)^[ \t]*[*_`]{0,3}结果[：:][ \t]*(?:成功|失败)') { throw '消息正文（-Message）不得包含独立行伪造终态指令（结果：成功/失败）。' }
    if ($n -match '(?m)^[ \t]*---[ \t]*$') { throw '消息正文（-Message）不得包含独立分隔线（---）。' }
    if ($n -match '\{\{|\}\}|(?i)<!--\s*dispatch:') { throw '消息正文（-Message）不得包含模板占位符或派单注释指令。' }
    return $n
}

function Assert-WeChatSafeAlbum {
    param([AllowNull()][AllowEmptyString()][string]$Album)
    if ([string]::IsNullOrEmpty($Album)) { return '' }
    if ([string]::IsNullOrWhiteSpace($Album)) { throw '相册名（-Album）不能为空白字符串。' }
    if ($Album -match '[\r\n\0\x01-\x1F\x7F\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]') { throw '相册名（-Album）不得包含换行、控制字符或不可见格式控制符。' }
    $t = $Album.Trim()
    if ($t.Length -lt 1 -or $t.Length -gt 60) { throw "相册名（-Album）长度必须在 1..60 字符范围内（当前 $($t.Length)）。" }
    if ($t -match '\[[^\]]*\]|(?i)AWAIT_CONFIRM|\{\{|\}\}|(?i)<!--\s*dispatch:|结果[：:]') { throw '相册名（-Album）不得包含控制指令、模板占位符或终态关键字。' }
    return $t
}

function Resolve-WeChatControlledRequest {
    param(
        [Parameter(Mandatory)][ValidateSet('send-text', 'send-screenshot')][string]$Action,
        [AllowNull()][AllowEmptyString()][string]$Recipient = '文件传输助手',
        [switch]$AllowNonSelfRecipient,
        [AllowNull()][AllowEmptyString()][string]$Message = '',
        [ValidateSet('landscape', 'standard')][string]$Mode = 'landscape',
        [AllowNull()][AllowEmptyString()][string]$Album = '',
        [ValidateRange(1, 60)][int]$TimeoutMin = 8
    )
    $rec = Assert-WeChatSafeRecipient -Recipient $Recipient
    $isSelf = ($rec -ceq $script:WeChatSelfRecipient)
    if (-not $isSelf -and -not $AllowNonSelfRecipient) {
        throw '安全门拒绝：目标收件人不是「文件传输助手」，必须显式传入 -AllowNonSelfRecipient 才允许继续（且设备端仍强制走 ConfirmOverlay，绝无免确认白名单）。'
    }
    $msg = ''; $alb = ''
    if ($Action -ceq 'send-text') {
        if (-not [string]::IsNullOrEmpty($Album)) { throw '-Album 参数仅适用于 send-screenshot，send-text 不允许传入 -Album。' }
        $msg = Assert-WeChatSafeMessage -Message $Message
    } else {
        if (-not [string]::IsNullOrEmpty($Message)) { throw '-Message 参数仅适用于 send-text，send-screenshot 不允许传入 -Message。' }
        $alb = Assert-WeChatSafeAlbum -Album $Album
    }
    return [pscustomobject]@{
        Action=$Action; Mode=$Mode; Recipient=$rec; IsSelfRecipient=$isSelf
        RecipientSummary=(Format-WeChatRecipientSummary -Recipient $rec); RecipientLen=$rec.Length
        Message=$msg; MessageLen=$msg.Length; MessageRedacted=$(if ($Action -ceq 'send-text') { "[REDACTED-LEN=$($msg.Length)]" } else { '' })
        Album=$alb; TimeoutMin=$TimeoutMin
    }
}

function Get-WeChatSendTextModeInstructions {
    param([Parameter(Mandatory)][ValidateSet('landscape', 'standard')][string]$Mode, [Parameter(Mandatory)][string]$RecipientDisplay, [Parameter(Mandatory)][string]$RecipientJson)
    if ($Mode -ceq 'landscape') {
        return (@(
            "1. **前台与横屏双窗核对（PA2553 已验通方案）**：先调用 ``foreground_app()``。若已在微信（``com.tencent.mm``）则沿用；仅在确认为解锁后的系统桌面时才可调用一次 ``app_launch(name=""com.tencent.mm"")``，随后复核 ``foreground_app()``。遇锁屏、系统拦截弹窗（``com.vivo.appfilter``）、登录墙或其他应用遮挡立即报失败停止。核对 ``foreground_app()`` 返回的 ``windows``，**只接受 ``window_topology=""same_app_multi""`` 的左右并排微信双窗**（跨应用分屏或未知多窗立即失败停止）。",
            "2. **左窗唯一精确导航至目标会话**：调用 ``ui_find(text=$RecipientJson, scroll_search=false)``，按完整文字、位置与窗口归属识别右窗顶部 1/5 标题：",
            "   - 若右窗已活动、持有焦点且顶部 1/5 标题精确匹配「$RecipientDisplay」，导航点击为零，直接进入第 3 步。",
            "   - 若右窗顶部 1/5 未见「$RecipientDisplay」标题，检查左窗（``pane=""left""`` 且 ``window_id`` 与左窗一致）是否**恰好存在 1 条**精确匹配「$RecipientDisplay」的命中（支持 ``source=""ocr""``、``role=""text""``，由网关执行 ``ocr_reverify=exact_nav`` 二次核验）；仅当命中数恰好为 1 时，对该唯一左窗 ``ref`` 调用一次 ``ui_action(action=""click"")``（报错或 ``E_STALE_REF`` 立即结束，零重试）。切窗后立即丢弃旧 ``ref``，重新调用 ``foreground_app()``、``ui_find(text=$RecipientJson, scroll_search=false)`` 与 ``keyboard_state(probe_cursor_anchor=true)`` 复核右窗顶部标题、活动态与焦点；无唯一精确匹配或切窗后标题不一致即立即失败停止。",
            "3. **右窗编辑栏焦点就位（``IME_CURSOR_ANCHOR`` / 冷 ``ChattingUI`` 聚焦）**：调用 ``keyboard_state(probe_cursor_anchor=true)``：",
            "   - **已聚焦（``IME_CURSOR_ANCHOR`` 分支）**：若 ``ui_find`` 已返回 ``focused_identity_source=""ime_cursor_anchor""`` 且 ``ime_cursor_anchor`` 证实右窗底部编辑栏（``pane=""right""``、``window_id`` 与右窗一致、``input_type_is_null=false``、非单位矩阵、``editor_bounds`` 位于右窗底部编辑行内），无需点击，直接进入第 4 步。",
            "   - **冷 ``ChattingUI``（``ime_cursor_anchor_reason=""input_type_null""``）**：仅在右窗顶部 1/5 已证实「$RecipientDisplay」标题时，调用一次 ``ui_find(text=""可按住转文字"", scroll_search=false)``；仅当右窗（``pane=""right""`` 且 ``window_id`` 与右窗一致）底部 1/5（含 ``source=""ocr""``、``role=""text""``）**恰好存在 1 条**命中时，才可对该唯一 ``ref`` 调用一次 ``ui_action(action=""click"")``（``ocr_reverify=exact_nav``；数量不为 1、落点不在底 1/5 或报错/``E_STALE_REF`` 即立即失败，严禁盲点空白区）。点后立即丢弃旧 ``ref``，重读 ``foreground_app()``、``ui_find(text=$RecipientJson, scroll_search=false)`` 与 ``keyboard_state(probe_cursor_anchor=true)`` 证实 ``input_type_is_null=false`` 与右窗有效 ``editor_bounds``；若仍缺失或为原生编辑框分支，仅可接受 ``ui_find(role=""input"", scroll_search=false)`` 返回的右窗底部唯一原生可编辑输入框（含 ``E`` 标志，未聚焦时至多点击一次并重读证实 ``E+F``）。无确凿右窗焦点证据时严禁输入。"
        ) -join "`n")
    }
    return (@(
        "1. **前台与标准单窗核对**：先调用 ``foreground_app()``。已在微信（``com.tencent.mm``）则沿用；仅在确认为解锁后的系统桌面时才可调用一次 ``app_launch(name=""com.tencent.mm"")`` 并复核前台。遇锁屏、系统拦截弹窗（``com.vivo.appfilter``）、登录墙或跨应用分屏/未知多窗立即失败停止。",
        "2. **标准单窗会话检索与标题核对**：调用 ``ui_find(text=$RecipientJson, scroll_search=false)`` 核对当前页是否已在目标会话「$RecipientDisplay」内且顶部标题精确匹配；若仍在聊天列表页，仅当列表中存在唯一精确匹配「$RecipientDisplay」的条目时调用一次 ``ui_action(action=""click"")``（支持 ``source=""ocr""`` 并受二次核验约束），或最多向上温和滚动一次后精确检索。严禁点击模糊匹配或无关联系人。进入会话后丢弃全部旧 ``ref``，重新调用 ``foreground_app()`` 与 ``ui_find(text=$RecipientJson, scroll_search=false)`` 核对顶部会话标题精确匹配「$RecipientDisplay」。",
        "3. **编辑栏聚焦核对**：调用 ``keyboard_state(probe_cursor_anchor=true)`` 与（按需）``ui_find(role=""input"", scroll_search=false)`` 核对底部编辑栏焦点；若尚未聚焦且存在唯一原生可编辑输入框（含 ``E`` 标志）或底栏唯一「可按住转文字」提示，仅可点击一次该唯一 ``ref`` 并重读证实输入焦点与 ``editor_bounds``（或原生 ``E+F``）。无确凿焦点证据时立即失败停止，严禁盲点空白区。"
    ) -join "`n")
}

function Render-WeChatControlledTaskContent {
    param([Parameter(Mandatory)][object]$Request, [Parameter(Mandatory)][string]$TemplateDir)
    $tName = if ($Request.Action -ceq 'send-text') { 'wechat-send-text.tmpl.md' } else { 'wechat-send-screenshot.tmpl.md' }
    $tPath = Join-Path $TemplateDir $tName
    if (-not (Test-Path -LiteralPath $tPath -PathType Leaf)) { throw "微信受控任务模板缺失：$tName" }
    $raw = [IO.File]::ReadAllText($tPath, [Text.UTF8Encoding]::new($false, $true))
    $sep = [regex]::Match($raw, '(?m)^---[ \t]*\r?$')
    if (-not $sep.Success) { throw "微信受控任务模板缺少 --- 分隔线：$tName" }
    $body = $raw.Substring($sep.Index + $sep.Length).Replace("`r`n", "`n").Trim()
    $recJson = ConvertTo-Json -InputObject ([string]$Request.Recipient) -Compress
    $vals = if ($Request.Action -ceq 'send-text') {
        @{
            '{{MODE_NAME}}'=[string]$Request.Mode; '{{RECIPIENT_DISPLAY}}'=[string]$Request.Recipient; '{{RECIPIENT_JSON}}'=$recJson
            '{{MESSAGE_JSON}}'=(ConvertTo-Json -InputObject ([string]$Request.Message) -Compress); '{{MESSAGE_LEN}}'=[string]$Request.MessageLen
            '{{MODE_INSTRUCTIONS}}'=(Get-WeChatSendTextModeInstructions -Mode ([string]$Request.Mode) -RecipientDisplay ([string]$Request.Recipient) -RecipientJson $recJson)
        }
    } else {
        $hasAlb = -not [string]::IsNullOrWhiteSpace([string]$Request.Album)
        $albJson = if ($hasAlb) { ConvertTo-Json -InputObject ([string]$Request.Album) -Compress } else { '' }
        @{
            '{{MODE_NAME}}'=[string]$Request.Mode; '{{RECIPIENT_DISPLAY}}'=[string]$Request.Recipient; '{{RECIPIENT_JSON}}'=$recJson
            '{{MEDIA_QUERY_CALL}}'=$(if ($hasAlb) { "media_query(type=""screenshot"", album=$albJson, limit=1)" } else { 'media_query(type="screenshot", limit=1)' })
            '{{ALBUM_NOTE}}'=$(if ($hasAlb) { "仅限指定相册 album=$albJson" } else { '默认筛选最新截屏（不指定 album 参数）' })
        }
    }
    foreach ($ph in $vals.Keys) { if (-not $body.Contains($ph, [StringComparison]::Ordinal)) { throw "微信受控任务模板缺少占位符 ${ph}：$tName" } }
    $rendered = [regex]::Replace($body, '\{\{[A-Z0-9_]+\}\}', { param($m) if ($vals.ContainsKey($m.Value)) { $vals[$m.Value] } else { $m.Value } })
    if ($rendered -match '\{\{[A-Z0-9_]+\}\}') { throw "微信受控任务模板渲染后残留未替换占位符：$($Matches[0])" }
    if ($rendered -cmatch '\A<!--\s*dispatch:\s*PA2553-landscape-prepare\s*-->') { throw '微信受控任务卡严禁携带只读横屏准备头标记。' }
    return $rendered
}

function Try-ParseWeChatInt64([AllowNull()][AllowEmptyString()][string]$Raw) {
    if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
    [int64]$v = 0
    if ([int64]::TryParse($Raw.Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return $null
}

function Get-WeChatDispatchObservation {
    param([AllowEmptyCollection()][string[]]$Lines, [AllowNull()][AllowEmptyString()][string]$SecretMessage = '', [AllowNull()][AllowEmptyString()][string]$SecretRecipient = '')
    if ($null -eq $Lines -or $Lines.Count -eq 0) { return '' }
    $col = [Collections.Generic.List[string]]::new(); $cap = $false
    foreach ($line in $Lines) {
        $t = [string]$line
        if (-not $cap) {
            if ($t -match '^\s*[*_`]{0,3}(?:关键观察|待处理前置条件)[：:]\s*(.*)$') { $cap = $true; if ($Matches[1].Trim()) { $col.Add($Matches[1].Trim()) }; continue }
            if ($t -match '^\s*预检失败[：:]\s*(.+)$') { $col.Add($Matches[1].Trim()); break }
        } else {
            if ($t -match '^\s*[*_`]{0,3}(?:新坑|剩余步骤|屏幕现状)[：:]' -or $t -match '^(?:note|fail_reason|trace|health_snapshot):|^>>>|^─{3,}') { break }
            if ($t.Trim()) { $col.Add($t.Trim()) }
        }
    }
    if ($col.Count -eq 0) { return '' }
    return ConvertTo-WeChatDesensitizedText -Text ($col -join "`n") -SecretMessage $SecretMessage -SecretRecipient $SecretRecipient -MaxLength 500
}

function Resolve-WeChatControlledOutcome {
    param(
        [AllowEmptyString()][string]$DispatchResult = '', [AllowEmptyString()][string]$FailReason = '',
        [AllowEmptyString()][string]$Note = '', [AllowEmptyString()][string]$DispatchText = '',
        [int]$ExitCode = 0, [switch]$DryRun, [switch]$LedgerAmbiguous
    )
    $mk = { param([bool]$ok,[string]$cls,[string]$fr,[string]$guide) [pscustomobject]@{ Ok=$ok; OutcomeClass=$cls; FailReason=$fr; UserGuidance=$guide } }
    $rn = if ([string]::IsNullOrWhiteSpace($DispatchResult)) { '' } else { $DispatchResult.Trim().ToLowerInvariant() }
    $frn = if ([string]::IsNullOrWhiteSpace($FailReason)) { '' } else { $FailReason.Trim().ToLowerInvariant() }
    $ns = if ([string]::IsNullOrWhiteSpace($Note)) { '' } else { $Note.Trim() }
    $ts = if ([string]::IsNullOrWhiteSpace($DispatchText)) { '' } else { $DispatchText }

    if ($DryRun) {
        if ($ExitCode -eq 0) { return & $mk $true 'dry_run' '' 'DryRun 校验通过：模板与派单参数已组装校验，未建锁、未落盘、未触碰设备。' }
        return & $mk $false 'failed' $(if ($frn) { $frn } else { "dry-run-exit-$ExitCode" }) "DryRun 校验失败（exit=$ExitCode），请检查派单环境或模板。"
    }
    if ($LedgerAmbiguous -or $frn -ceq 'ledger-ambiguous') {
        return & $mk $false 'uncertain_timeout' 'ledger-ambiguous' '结果未知（ledger-ambiguous）：台账中同一 slug 存在多条重复记录导致归因歧义，无法确认微信实际发送状态；严禁自动重发或补点，请立即在设备上现场核对微信聊天记录！'
    }
    $uncReasons = @('dispatch-timeout','in-flight-tool-interrupted','mcp-transport-failure','tool-timeout')
    $hardUnc = ($frn -in $uncReasons -or $ns -match '(?i)\b(in-flight-tool-interrupted|mcp-transport-failure)\b' -or
        $ts -match '(?m)^fail_reason:\s*(dispatch-timeout|in-flight-tool-interrupted|mcp-transport-failure|tool-timeout)\b' -or
        $ts -match '(?m)^note:.*\b(in-flight-tool-interrupted|mcp-transport-failure)\b')
    $expConfirmTo = ($frn -ceq 'confirm-timeout' -or $ts -match '(?m)^fail_reason:\s*confirm-timeout\b')

    if ($ExitCode -eq 0 -and $rn -ceq 'success' -and [string]::IsNullOrWhiteSpace($frn) -and -not $hardUnc -and -not $expConfirmTo -and
        $ns -notmatch '(?i)\b(gateway-tool-failure|unauthorized-mcp-server|brain-output-limit)\b') {
        return & $mk $true 'confirmed_and_verified' '' '已由设备端 ConfirmOverlay 批准并完成本地发送后界面核对（不代表已核实对端查收）。'
    }
    if ($expConfirmTo -and -not $hardUnc) {
        return & $mk $false 'safety_terminal' 'confirm-timeout' '已命中安全终态（confirm-timeout）：设备端 ConfirmOverlay 确认超时未放行，已终止且严禁自动重试或绕过确认。'
    }
    if ($rn -ceq 'timeout' -or $hardUnc) {
        $rr = if ($frn -in $uncReasons) { $frn }
            elseif ($ns -match '(?i)\b(in-flight-tool-interrupted|mcp-transport-failure)\b') { $Matches[1].ToLowerInvariant() }
            elseif ($ts -match '(?m)^fail_reason:\s*(dispatch-timeout|in-flight-tool-interrupted|mcp-transport-failure|tool-timeout)\b') { $Matches[1].ToLowerInvariant() }
            elseif ($ts -match '(?m)^note:.*\b(in-flight-tool-interrupted|mcp-transport-failure)\b') { $Matches[1].ToLowerInvariant() }
            else { 'dispatch-timeout' }
        return & $mk $false 'uncertain_timeout' $rr "结果未知（$rr）：派单超时或传输中断，无法确认微信是否已发出；严禁自动重发或补点，请立即在设备上现场核对微信聊天记录！"
    }

    $safetyReasons = @('safety-denied','confirm-timeout','stale-context','confirm-required','perm-missing','channel-down')
    $ms = ''
    if ($frn -in $safetyReasons) { $ms = $frn }
    elseif ($ts -match '(?m)^fail_reason:\s*(safety-denied|confirm-timeout|stale-context|confirm-required|perm-missing|channel-down)\b') { $ms = $Matches[1].ToLowerInvariant() }
    else {
        foreach ($pair in @(@('E_CONFIRM_TIMEOUT','confirm-timeout'),@('E_STALE_REF','stale-context'),@('E_BLOCKED','safety-denied'),@('E_CONFIRM_REQUIRED','confirm-required'),@('E_PERM_MISSING','perm-missing'),@('E_CHANNEL_DOWN','channel-down'))) {
            if ($ts -match "(?<![A-Z0-9_])$($pair[0])(?![A-Z0-9_])" -and ($pair[0] -cne 'E_BLOCKED' -or $ts -notmatch 'test-control')) { $ms = $pair[1]; break }
        }
    }
    if ($ms) { return & $mk $false 'safety_terminal' $ms "已命中安全终态（$ms）：临界动作被拒绝、确认超时或上下文失效，已终止且严禁自动重试或绕过确认。" }
    if ($ts -match '(?<![A-Z0-9_])E_TIMEOUT(?![A-Z0-9_])') {
        return & $mk $false 'uncertain_timeout' 'tool-timeout' '结果未知（tool-timeout）：工具调用超时，无法确认微信是否已发出；严禁自动重发或补点，请立即在设备上现场核对微信聊天记录！'
    }
    if ($rn -ceq 'paused') {
        return & $mk $false 'failed' 'precondition-paused' '前置条件未满足而暂停（尚未发送）：请现场完成前置处理后按需重新发起，严禁通过 PC 恢复替代设备端 ConfirmOverlay。'
    }
    $fb = if ($frn) { $frn } elseif ($rn -and $rn -cne 'fail') { $rn } else { "dispatch-exit-$ExitCode" }
    return & $mk $false 'failed' $fb "任务在前置或核对阶段失败（$fb）：未完成发送且严禁自动重试，请排查原因后按需重新发起。"
}

function Invoke-WeChatControlledWorkflow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][ValidateSet('send-text', 'send-screenshot')][string]$Action,
        [string]$Recipient = '文件传输助手',
        [switch]$AllowNonSelfRecipient,
        [string]$Message = '',
        [ValidateSet('landscape', 'standard')][string]$Mode = 'landscape',
        [string]$Album = '',
        [ValidateRange(1, 60)][int]$TimeoutMin = 8,
        [string]$Model = '',
        [AllowEmptyString()][string]$Serial = '',
        [switch]$HasExplicitSerial,
        [ValidateRange(0, 65535)][int]$LocalPort = 0,
        [string]$DispatchScriptPath = '',
        [string]$LedgerPath = '',
        [string]$LockPath = '',
        [switch]$DryRun
    )
    if ($PSBoundParameters.ContainsKey('Serial') -and -not $PSBoundParameters.ContainsKey('HasExplicitSerial')) { $HasExplicitSerial = $true }
    if ($HasExplicitSerial -or -not [string]::IsNullOrEmpty($Serial)) { $Serial = Assert-GatewayValidSerial -Serial $Serial }
    if ($LocalPort -ne 0 -and ($LocalPort -lt 1024 -or $LocalPort -gt 65535)) { throw "本地转发端口（-LocalPort）必须在 1024..65535 范围内（实际：$LocalPort）。" }

    $req = Resolve-WeChatControlledRequest -Action $Action -Recipient $Recipient -AllowNonSelfRecipient:$AllowNonSelfRecipient -Message $Message -Mode $Mode -Album $Album -TimeoutMin $TimeoutMin
    $resDispatch = if ($DispatchScriptPath) { $DispatchScriptPath } else { Join-Path $RepoRoot 'scripts\dispatch.ps1' }
    $resLedger = if ($LedgerPath) { $LedgerPath } else { Join-Path $RepoRoot 'docs\runs\ledger.csv' }
    $checksDir = Join-Path $RepoRoot '.checks'
    $resLock = if ($LockPath) { $LockPath } else { Join-Path $checksDir 'wechat-controlled.lock' }
    if (-not (Test-Path -LiteralPath $resDispatch -PathType Leaf)) { throw "派单脚本不存在：$([IO.Path]::GetFileName($resDispatch))" }

    $rendered = Render-WeChatControlledTaskContent -Request $req -TemplateDir (Join-Path $RepoRoot 'scripts\tasks')
    $runStamp = Get-Date -Format 'yyyyMMdd-HHmmss'; $nonce = [guid]::NewGuid().ToString('N').Substring(0, 12)
    $slug = "wc-$($req.Action)-$($req.Mode)-$runStamp-$nonce"
    $pwsh = (Get-Process -Id $PID).Path
    $secRec = if ($req.IsSelfRecipient) { '' } else { $req.Recipient }
    $lockStream = $null; $tempTask = ''

    if (-not $DryRun) {
        $ld = Split-Path -Parent $resLock; if ($ld) { New-Item -ItemType Directory -Force -Path $ld | Out-Null }
        try { $lockStream = [IO.File]::Open($resLock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch { throw "已有另一个微信受控工作流正在运行（锁文件：$([IO.Path]::GetFileName($resLock))），拒绝并发执行。" }
    }

    try {
        New-Item -ItemType Directory -Force -Path $checksDir | Out-Null
        $tempTask = Join-Path $checksDir ("wechat-controlled-{0}-{1}-{2}.md" -f $req.Action, $PID, $nonce)
        [IO.File]::WriteAllText($tempTask, $rendered + "`n", [Text.UTF8Encoding]::new($false))
        $dArgs = @('-TaskFile',$tempTask,'-Slug',$slug,'-TimeoutMin',"$($req.TimeoutMin)")
        if ($Serial) { $dArgs += @('-Serial',$Serial) }
        if ($LocalPort -gt 0) { $dArgs += @('-LocalPort',"$LocalPort") }
        if ($Model) { $dArgs += @('-Model',$Model) }
        if ($DryRun) { $dArgs += '-DryRun' }

        $beforeCount = @(if (-not $DryRun) { Read-DispatchLedgerRows -Path $resLedger }).Count
        $sw = [Diagnostics.Stopwatch]::StartNew(); $global:LASTEXITCODE = 0
        $dLines = @(& $pwsh -NoProfile -File $resDispatch @dArgs 2>&1 | ForEach-Object { "$_" })
        $dExit = $LASTEXITCODE; $sw.Stop(); $dText = ($dLines -join "`n")

        $row = $null; $amb = $false; $ambNote = ''
        if (-not $DryRun) {
            $after = @(Read-DispatchLedgerRows -Path $resLedger)
            if ($after.Count -gt $beforeCount) {
                $bySlug = @($after[$beforeCount..($after.Count - 1)] | Where-Object { (Get-ObjectPropString $_ 'slug') -ceq $slug })
                if ($bySlug.Count -eq 1) { $row = $bySlug[0] }
                elseif ($bySlug.Count -gt 1) { $amb = $true; $ambNote = "ledger-ambiguous(count=$($bySlug.Count))" }
            }
        }
        $dRes = ''; $rFr = ''; $rNote = ''; $dur = [int64][Math]::Round($sw.Elapsed.TotalSeconds)
        $turns = $null; $inT = $null; $outT = $null; $cr = $null; $trace = ''
        if ($DryRun) {
            $dRes = if ($dExit -eq 0) { 'dry-run' } else { 'fail' }
            $rFr = if ($dExit -eq 0) { '' } else { "dry-run-exit-$dExit" }
        } elseif ($null -ne $row) {
            $dRes = Get-ObjectPropString $row 'result'; $rFr = Get-ObjectPropString $row 'fail_reason'
            $pd = Try-ParseWeChatInt64 (Get-ObjectPropString $row 'dur_s'); if ($null -ne $pd) { $dur = $pd }
            $turns = Try-ParseWeChatInt64 (Get-ObjectPropString $row 'turns'); $inT = Try-ParseWeChatInt64 (Get-ObjectPropString $row 'in_tok')
            $outT = Try-ParseWeChatInt64 (Get-ObjectPropString $row 'out_tok'); $cr = Try-ParseWeChatInt64 (Get-ObjectPropString $row 'cache_read')
            $rt = Get-ObjectPropString $row 'trace_file'; if ($rt) { $trace = [IO.Path]::GetFileName($rt) }
            $rNote = Get-ObjectPropString $row 'note'
        } else {
            $dRes = if ($dText -match '派单结果：([A-Za-z0-9_-]+)') { $Matches[1] } elseif ($dExit -eq 0) { 'success' } else { 'fail' }
            if ($dText -match '(?m)^fail_reason:\s*([A-Za-z0-9_-]+)') { $rFr = $Matches[1] }
            if ($dText -match '(?m)^note:\s*(.+)$') { $rNote = $Matches[1].Trim() }
            if ($dText -match '(?m)^trace:\s*(.+)$' -and $Matches[1].Trim()) { $trace = [IO.Path]::GetFileName($Matches[1].Trim()) }
        }
        if ($amb) { $rNote = if ($rNote) { "$rNote | $ambNote" } else { $ambNote } }

        $out = Resolve-WeChatControlledOutcome -DispatchResult $dRes -FailReason $rFr -Note $rNote -DispatchText $dText -ExitCode $dExit -DryRun:$DryRun -LedgerAmbiguous:$amb
        $redact = { param([string]$v,[int]$max) ConvertTo-WeChatDesensitizedText -Text $v -SecretMessage $req.Message -SecretRecipient $secRec -MaxLength $max }
        return [pscustomobject]@{
            ok=[bool]$out.Ok; outcome_class=[string]$out.OutcomeClass; action=[string]$req.Action; mode=[string]$req.Mode
            slug=$slug; dry_run=[bool]$DryRun; is_self_recipient=[bool]$req.IsSelfRecipient
            recipient_summary=[string]$req.RecipientSummary; recipient_len=[int]$req.RecipientLen
            message_len=[int]$req.MessageLen; message_redacted=[string]$req.MessageRedacted
            album_summary=$(if ($req.Album) { ConvertTo-WeChatDesensitizedText -Text $req.Album -MaxLength 60 } else { '' })
            dispatch_count=1; dispatch_result=$dRes; fail_reason=(& $redact $out.FailReason 80); exit_code=[int]$dExit
            dur_s=$dur; turns=$turns; in_tok=$inT; out_tok=$outT; cache_read=$cr
            trace_file=(& $redact $trace 120); note=(& $redact $rNote 240)
            observation=$(if ($DryRun) { '' } else { Get-WeChatDispatchObservation -Lines $dLines -SecretMessage $req.Message -SecretRecipient $secRec })
            user_guidance=(& $redact $out.UserGuidance 240)
        }
    } finally {
        if ($tempTask -and (Test-Path -LiteralPath $tempTask -PathType Leaf)) { try { Remove-Item -LiteralPath $tempTask -Force -ErrorAction SilentlyContinue } catch {} }
        if ($null -ne $lockStream) { try { $lockStream.Dispose() } catch {}; $lockStream = $null }
    }
}
