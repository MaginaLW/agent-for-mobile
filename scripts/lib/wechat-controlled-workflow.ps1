#Requires -Version 7.5
<#
微信受控快捷工作流纯函数库与受控编排核心。

严格独立于日常只读编排器（run-daily-readonly.ps1），封装：
- 输入校验与防提示词/终态注入（收件人、消息正文、相册名与参数互斥）
- 非「文件传输助手」纵深防御门禁（必须显式 -AllowNonSelfRecipient；且网关侧仍无免确认白名单）
- 模板渲染（wechat-send-text.tmpl.md / wechat-send-screenshot.tmpl.md，单趟占位符替换）
- 隐私脱敏（严禁在返回值与终端摘要回显消息明文、32 位裸 hex、Bearer 或本机绝对路径）
- 安全终态与超时结果分类（confirmed_and_verified / safety_terminal / uncertain_timeout / failed / dry_run）
- 单次派单编排（独占文件锁、严禁自动重试、严禁调用 -Confirm/RESUME）
#>

$script:WeChatSelfRecipient = '文件传输助手'
Set-StrictMode -Version 3.0

if (-not (Get-Command Assert-GatewayValidSerial -CommandType Function -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'dispatch-profile.ps1')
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

    # 优先抹除消息明文及其 JSON 转义形态，防止日志/摘要/回显泄漏
    if (-not [string]::IsNullOrEmpty($SecretMessage)) {
        $normSecret = $SecretMessage.Replace("`r`n", "`n").Replace("`r", "`n")
        $redactedTag = "[REDACTED-LEN=$($normSecret.Length)]"
        $jsonLiteral = ConvertTo-Json -InputObject $normSecret -Compress
        if ($jsonLiteral.Length -ge 2) {
            $clean = $clean.Replace($jsonLiteral, $redactedTag)
            $jsonInner = $jsonLiteral.Substring(1, $jsonLiteral.Length - 2)
            if ($jsonInner.Length -ge 2 -and $jsonInner -cne $normSecret) {
                $clean = $clean.Replace($jsonInner, $redactedTag)
            }
        }
        if ($normSecret.Length -ge 3) {
            $clean = $clean.Replace($normSecret, $redactedTag)
        }
        else {
            $clean = [regex]::Replace(
                $clean,
                '(?<![A-Za-z0-9_])' + [regex]::Escape($normSecret) + '(?![A-Za-z0-9_])',
                [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $redactedTag }
            )
        }
        if ($normSecret.Contains("`n")) {
            foreach ($part in ($normSecret -split "`n")) {
                $pTrim = $part.Trim()
                if ($pTrim.Length -ge 4) {
                    $clean = $clean.Replace($pTrim, $redactedTag)
                }
            }
        }
    }

    # 非「文件传输助手」收件人按需脱敏，避免真人联系人姓名外泄到摘要
    if (-not [string]::IsNullOrEmpty($SecretRecipient) -and $SecretRecipient -cne $script:WeChatSelfRecipient) {
        $recipientTag = Format-WeChatRecipientSummary -Recipient $SecretRecipient
        $recipientJson = ConvertTo-Json -InputObject $SecretRecipient -Compress
        $clean = $clean.Replace($recipientJson, $recipientTag)
        $clean = $clean.Replace($SecretRecipient, $recipientTag)
    }

    # 脱敏无线 ADB 局域网 IPv4:port
    $clean = [regex]::Replace($clean, '(?<![0-9.])(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}:\d{1,5}(?!\d)', '<wireless-endpoint>')
    # 脱敏 Bearer 凭据与 32 位裸 hex token
    $clean = [regex]::Replace($clean, '(?i)\bBearer\s+[A-Za-z0-9._\-+/=]{8,}', 'Bearer <redacted>')
    $clean = [regex]::Replace($clean, '(?<![0-9A-Za-z_])[0-9a-fA-F]{32}(?![0-9A-Za-z_])', '<redacted-hex>')
    # 脱敏本机绝对路径（Windows 盘符路径与常见 Unix 用户目录）
    $clean = [regex]::Replace($clean, '(?i)(?<![A-Za-z0-9_])[A-Z]:[\\/][^\s"''<>|)\]]+', '<local-path>')
    $clean = [regex]::Replace($clean, '(?<![A-Za-z0-9_])/(?:Users|home)/[^\s"''<>|)\]]+', '<local-path>')
    # 脱敏手机号与短信验证码
    $clean = [regex]::Replace($clean, '(?<!\d)1[3-9]\d{9}(?!\d)', '1**********')
    $clean = [regex]::Replace($clean, '(验证码[^\d]{0,6})\d{4,8}', '$1******')

    $clean = $clean.Trim()
    if ($MaxLength -gt 0 -and $clean.Length -gt $MaxLength) {
        $clean = $clean.Substring(0, $MaxLength).TrimEnd() + '...(truncated)'
    }
    return $clean
}

function Format-WeChatRecipientSummary {
    param([Parameter(Mandatory)][string]$Recipient)

    if ($Recipient -ceq $script:WeChatSelfRecipient) {
        return $script:WeChatSelfRecipient
    }
    return "[NON-SELF-LEN=$($Recipient.Length)]"
}

function Assert-WeChatSafeRecipient {
    param([AllowNull()][AllowEmptyString()][string]$Recipient)

    if ([string]::IsNullOrWhiteSpace($Recipient)) {
        throw '收件人（-Recipient）不能为空白。'
    }
    if ($Recipient -match '[\r\n\0\x01-\x1F\x7F\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]') {
        throw '收件人（-Recipient）不得包含换行、控制字符或不可见格式控制符。'
    }
    $trimmed = $Recipient.Trim()
    if ($trimmed.Length -lt 1 -or $trimmed.Length -gt 40) {
        throw "收件人（-Recipient）长度必须在 1..40 字符范围内（当前 $($trimmed.Length)）。"
    }
    if ($trimmed -match '\[[^\]]*\]' -or $trimmed -match '(?i)AWAIT_CONFIRM') {
        throw '收件人（-Recipient）不得包含方括号控制指令或 AWAIT_CONFIRM 注入标记。'
    }
    if ($trimmed -match '\{\{|\}\}' -or $trimmed -match '(?i)<!--\s*dispatch:' -or $trimmed -match '结果[：:]') {
        throw '收件人（-Recipient）不得包含模板占位符、派单注释或终态指令关键字。'
    }
    return $trimmed
}

function Assert-WeChatSafeMessage {
    param([AllowNull()][AllowEmptyString()][string]$Message)

    if ([string]::IsNullOrWhiteSpace($Message)) {
        throw 'send-text 模式必须提供非空消息正文（-Message）。'
    }
    $normalized = $Message.Replace("`r`n", "`n")
    if ($normalized -match '[\r\x00-\x09\x0B-\x1F\x7F\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]') {
        throw '消息正文（-Message）不得包含 NUL、孤立回车、控制字符或不可见格式控制符。'
    }
    if ($normalized.Length -lt 1 -or $normalized.Length -gt 500) {
        throw "消息正文（-Message）长度必须在 1..500 字符范围内（当前 $($normalized.Length)）。"
    }
    if ($normalized.StartsWith("`n", [StringComparison]::Ordinal) -or
        $normalized.EndsWith("`n", [StringComparison]::Ordinal) -or
        $normalized -match "\n[ \t]*\n") {
        throw '消息正文（-Message）仅允许单层换行，禁止首尾换行或空行分段。'
    }
    if ($normalized -match '(?i)\[\s*AWAIT_CONFIRM\s*\]') {
        throw '消息正文（-Message）包含禁止的暂停控制指令 [AWAIT_CONFIRM]。'
    }
    if ($normalized -match '(?m)^[ \t]*[*_`]{0,3}结果[：:][ \t]*(?:成功|失败)') {
        throw '消息正文（-Message）不得包含独立行伪造终态指令（结果：成功/失败）。'
    }
    if ($normalized -match '(?m)^[ \t]*---[ \t]*$') {
        throw '消息正文（-Message）不得包含独立分隔线（---）。'
    }
    if ($normalized -match '\{\{|\}\}' -or $normalized -match '(?i)<!--\s*dispatch:') {
        throw '消息正文（-Message）不得包含模板占位符或派单注释指令。'
    }
    return $normalized
}

function Assert-WeChatSafeAlbum {
    param([AllowNull()][AllowEmptyString()][string]$Album)

    if ([string]::IsNullOrEmpty($Album)) { return '' }
    if ([string]::IsNullOrWhiteSpace($Album)) {
        throw '相册名（-Album）不能为空白字符串。'
    }
    if ($Album -match '[\r\n\0\x01-\x1F\x7F\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]') {
        throw '相册名（-Album）不得包含换行、控制字符或不可见格式控制符。'
    }
    $trimmed = $Album.Trim()
    if ($trimmed.Length -lt 1 -or $trimmed.Length -gt 60) {
        throw "相册名（-Album）长度必须在 1..60 字符范围内（当前 $($trimmed.Length)）。"
    }
    if ($trimmed -match '\[[^\]]*\]' -or $trimmed -match '(?i)AWAIT_CONFIRM' -or
        $trimmed -match '\{\{|\}\}' -or $trimmed -match '(?i)<!--\s*dispatch:' -or
        $trimmed -match '结果[：:]') {
        throw '相册名（-Album）不得包含控制指令、模板占位符或终态关键字。'
    }
    return $trimmed
}

function Resolve-WeChatControlledRequest {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('send-text', 'send-screenshot')]
        [string]$Action,
        [AllowNull()][AllowEmptyString()][string]$Recipient = '文件传输助手',
        [switch]$AllowNonSelfRecipient,
        [AllowNull()][AllowEmptyString()][string]$Message = '',
        [ValidateSet('landscape', 'standard')]
        [string]$Mode = 'landscape',
        [AllowNull()][AllowEmptyString()][string]$Album = '',
        [ValidateRange(1, 60)]
        [int]$TimeoutMin = 8
    )

    $safeRecipient = Assert-WeChatSafeRecipient -Recipient $Recipient
    $isSelf = ($safeRecipient -ceq $script:WeChatSelfRecipient)
    if (-not $isSelf -and -not $AllowNonSelfRecipient) {
        throw '安全门拒绝：目标收件人不是「文件传输助手」，必须显式传入 -AllowNonSelfRecipient 才允许继续（且设备端仍强制走 ConfirmOverlay，绝无免确认白名单）。'
    }

    $safeMessage = ''
    $safeAlbum = ''
    if ($Action -ceq 'send-text') {
        if (-not [string]::IsNullOrEmpty($Album)) {
            throw '-Album 参数仅适用于 send-screenshot，send-text 不允许传入 -Album。'
        }
        $safeMessage = Assert-WeChatSafeMessage -Message $Message
    }
    else {
        if (-not [string]::IsNullOrEmpty($Message)) {
            throw '-Message 参数仅适用于 send-text，send-screenshot 不允许传入 -Message。'
        }
        $safeAlbum = Assert-WeChatSafeAlbum -Album $Album
    }

    $messageLen = $safeMessage.Length
    $messageRedacted = if ($Action -ceq 'send-text') { "[REDACTED-LEN=$messageLen]" } else { '' }

    return [pscustomobject]@{
        Action           = $Action
        Mode             = $Mode
        Recipient        = $safeRecipient
        IsSelfRecipient  = $isSelf
        RecipientSummary = (Format-WeChatRecipientSummary -Recipient $safeRecipient)
        RecipientLen     = $safeRecipient.Length
        Message          = $safeMessage
        MessageLen       = $messageLen
        MessageRedacted  = $messageRedacted
        Album            = $safeAlbum
        TimeoutMin       = $TimeoutMin
    }
}

function Get-WeChatSendTextModeInstructions {
    param(
        [Parameter(Mandatory)][ValidateSet('landscape', 'standard')][string]$Mode,
        [Parameter(Mandatory)][string]$RecipientDisplay,
        [Parameter(Mandatory)][string]$RecipientJson
    )

    if ($Mode -ceq 'landscape') {
        $lines = @(
            "1. **前台与横屏双窗核对（PA2553 已验通方案）**：先调用 ``foreground_app()``。若已在微信（``com.tencent.mm``）则沿用；仅在确认为解锁后的系统桌面时才可调用一次 ``app_launch(name=""com.tencent.mm"")``，随后复核 ``foreground_app()``。遇锁屏、系统拦截弹窗（``com.vivo.appfilter``）、登录墙或其他应用遮挡立即报失败停止。核对 ``foreground_app()`` 返回的 ``windows``，**只接受 ``window_topology=""same_app_multi""`` 的左右并排微信双窗**（跨应用分屏或未知多窗立即失败停止）。",
            "2. **左窗唯一精确导航至目标会话**：调用 ``ui_find(text=$RecipientJson, scroll_search=false)``，按完整文字、位置与窗口归属识别右窗顶部 1/5 标题：",
            "   - 若右窗已活动、持有焦点且顶部 1/5 标题精确匹配「$RecipientDisplay」，导航点击为零，直接进入第 3 步。",
            "   - 若右窗顶部 1/5 未见「$RecipientDisplay」标题，检查左窗（``pane=""left""`` 且 ``window_id`` 与左窗一致）是否**恰好存在 1 条**精确匹配「$RecipientDisplay」的命中（支持 ``source=""ocr""``、``role=""text""``，由网关执行 ``ocr_reverify=exact_nav`` 二次核验）；仅当命中数恰好为 1 时，对该唯一左窗 ``ref`` 调用一次 ``ui_action(action=""click"")``（报错或 ``E_STALE_REF`` 立即结束，零重试）。切窗后立即丢弃旧 ``ref``，重新调用 ``foreground_app()``、``ui_find(text=$RecipientJson, scroll_search=false)`` 与 ``keyboard_state(probe_cursor_anchor=true)`` 复核右窗顶部标题、活动态与焦点；无唯一精确匹配或切窗后标题不一致即立即失败停止。",
            "3. **右窗编辑栏焦点就位（``IME_CURSOR_ANCHOR`` / 冷 ``ChattingUI`` 聚焦）**：调用 ``keyboard_state(probe_cursor_anchor=true)``：",
            "   - **已聚焦（``IME_CURSOR_ANCHOR`` 分支）**：若 ``ui_find`` 已返回 ``focused_identity_source=""ime_cursor_anchor""`` 且 ``ime_cursor_anchor`` 证实右窗底部编辑栏（``pane=""right""``、``window_id`` 与右窗一致、``input_type_is_null=false``、非单位矩阵、``editor_bounds`` 位于右窗底部编辑行内），无需点击，直接进入第 4 步。",
            "   - **冷 ``ChattingUI``（``ime_cursor_anchor_reason=""input_type_null""``）**：仅在右窗顶部 1/5 已证实「$RecipientDisplay」标题时，调用一次 ``ui_find(text=""可按住转文字"", scroll_search=false)``；仅当右窗（``pane=""right""`` 且 ``window_id`` 与右窗一致）底部 1/5（含 ``source=""ocr""``、``role=""text""``）**恰好存在 1 条**命中时，才可对该唯一 ``ref`` 调用一次 ``ui_action(action=""click"")``（``ocr_reverify=exact_nav``；数量不为 1、落点不在底 1/5 或报错/``E_STALE_REF`` 即立即失败，严禁盲点空白区）。点后立即丢弃旧 ``ref``，重读 ``foreground_app()``、``ui_find(text=$RecipientJson, scroll_search=false)`` 与 ``keyboard_state(probe_cursor_anchor=true)`` 证实 ``input_type_is_null=false`` 与右窗有效 ``editor_bounds``；若仍缺失或为原生编辑框分支，仅可接受 ``ui_find(role=""input"", scroll_search=false)`` 返回的右窗底部唯一原生可编辑输入框（含 ``E`` 标志，未聚焦时至多点击一次并重读证实 ``E+F``）。无确凿右窗焦点证据时严禁输入。"
        )
        return ($lines -join "`n")
    }

    $stdLines = @(
        "1. **前台与标准单窗核对**：先调用 ``foreground_app()``。已在微信（``com.tencent.mm``）则沿用；仅在确认为解锁后的系统桌面时才可调用一次 ``app_launch(name=""com.tencent.mm"")`` 并复核前台。遇锁屏、系统拦截弹窗（``com.vivo.appfilter``）、登录墙或跨应用分屏/未知多窗立即失败停止。",
        "2. **标准单窗会话检索与标题核对**：调用 ``ui_find(text=$RecipientJson, scroll_search=false)`` 核对当前页是否已在目标会话「$RecipientDisplay」内且顶部标题精确匹配；若仍在聊天列表页，仅当列表中存在唯一精确匹配「$RecipientDisplay」的条目时调用一次 ``ui_action(action=""click"")``（支持 ``source=""ocr""`` 并受二次核验约束），或最多向上温和滚动一次后精确检索。严禁点击模糊匹配或无关联系人。进入会话后丢弃全部旧 ``ref``，重新调用 ``foreground_app()`` 与 ``ui_find(text=$RecipientJson, scroll_search=false)`` 核对顶部会话标题精确匹配「$RecipientDisplay」。",
        "3. **编辑栏聚焦核对**：调用 ``keyboard_state(probe_cursor_anchor=true)`` 与（按需）``ui_find(role=""input"", scroll_search=false)`` 核对底部编辑栏焦点；若尚未聚焦且存在唯一原生可编辑输入框（含 ``E`` 标志）或底栏唯一「可按住转文字」提示，仅可点击一次该唯一 ``ref`` 并重读证实输入焦点与 ``editor_bounds``（或原生 ``E+F``）。无确凿焦点证据时立即失败停止，严禁盲点空白区。"
    )
    return ($stdLines -join "`n")
}

function Render-WeChatControlledTaskContent {
    param(
        [Parameter(Mandatory)][object]$Request,
        [Parameter(Mandatory)][string]$TemplateDir
    )

    $templateName = if ($Request.Action -ceq 'send-text') {
        'wechat-send-text.tmpl.md'
    }
    else {
        'wechat-send-screenshot.tmpl.md'
    }
    $templatePath = Join-Path $TemplateDir $templateName
    if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf)) {
        throw "微信受控任务模板缺失：$templateName"
    }

    $raw = [IO.File]::ReadAllText($templatePath, [Text.UTF8Encoding]::new($false, $true))
    $separator = [regex]::Match($raw, '(?m)^---[ \t]*\r?$')
    if (-not $separator.Success) {
        throw "微信受控任务模板缺少 --- 分隔线：$templateName"
    }
    $body = $raw.Substring($separator.Index + $separator.Length).Replace("`r`n", "`n").Trim()

    $recipientJson = ConvertTo-Json -InputObject ([string]$Request.Recipient) -Compress
    $values = @{}
    if ($Request.Action -ceq 'send-text') {
        $messageJson = ConvertTo-Json -InputObject ([string]$Request.Message) -Compress
        $modeInstructions = Get-WeChatSendTextModeInstructions `
            -Mode ([string]$Request.Mode) `
            -RecipientDisplay ([string]$Request.Recipient) `
            -RecipientJson $recipientJson
        $values = @{
            '{{MODE_NAME}}'         = [string]$Request.Mode
            '{{RECIPIENT_DISPLAY}}' = [string]$Request.Recipient
            '{{RECIPIENT_JSON}}'    = $recipientJson
            '{{MESSAGE_JSON}}'      = $messageJson
            '{{MESSAGE_LEN}}'       = [string]$Request.MessageLen
            '{{MODE_INSTRUCTIONS}}' = $modeInstructions
        }
    }
    else {
        $mediaQueryCall = if ([string]::IsNullOrWhiteSpace([string]$Request.Album)) {
            'media_query(type="screenshot", limit=1)'
        }
        else {
            $albumJson = ConvertTo-Json -InputObject ([string]$Request.Album) -Compress
            "media_query(type=""screenshot"", album=$albumJson, limit=1)"
        }
        $albumNote = if ([string]::IsNullOrWhiteSpace([string]$Request.Album)) {
            '默认筛选最新截屏（不指定 album 参数）'
        }
        else {
            $albumJson = ConvertTo-Json -InputObject ([string]$Request.Album) -Compress
            "仅限指定相册 album=$albumJson"
        }
        $values = @{
            '{{MODE_NAME}}'         = [string]$Request.Mode
            '{{RECIPIENT_DISPLAY}}' = [string]$Request.Recipient
            '{{RECIPIENT_JSON}}'    = $recipientJson
            '{{MEDIA_QUERY_CALL}}'  = $mediaQueryCall
            '{{ALBUM_NOTE}}'        = $albumNote
        }
    }

    foreach ($placeholder in $values.Keys) {
        if (-not $body.Contains($placeholder, [StringComparison]::Ordinal)) {
            throw "微信受控任务模板缺少占位符 ${placeholder}：$templateName"
        }
    }

    # 单趟正则替换，避免替换值自身被二次展开为占位符
    $rendered = [regex]::Replace($body, '\{\{[A-Z0-9_]+\}\}', {
        param($m)
        $token = $m.Value
        if ($values.ContainsKey($token)) {
            return $values[$token]
        }
        return $token
    })

    if ($rendered -match '\{\{[A-Z0-9_]+\}\}') {
        throw "微信受控任务模板渲染后残留未替换占位符：$($Matches[0])"
    }
    if ($rendered -cmatch '\A<!--\s*dispatch:\s*PA2553-landscape-prepare\s*-->') {
        throw '微信受控任务卡严禁携带只读横屏准备头标记。'
    }

    return $rendered
}

function Read-WeChatLedgerRows {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @()
    }
    return @(Import-Csv -LiteralPath $Path -Encoding utf8)
}

function Get-WeChatRowProp {
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][string]$Name
    )
    $prop = $Row.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return '' }
    return [string]$prop.Value
}

function Try-ParseWeChatInt64 {
    param([AllowNull()][AllowEmptyString()][string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
    $val = [int64]0
    if ([int64]::TryParse($Raw.Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$val)) {
        return $val
    }
    return $null
}

function Get-WeChatDispatchObservation {
    param(
        [AllowEmptyCollection()][string[]]$Lines,
        [AllowNull()][AllowEmptyString()][string]$SecretMessage = '',
        [AllowNull()][AllowEmptyString()][string]$SecretRecipient = ''
    )

    if ($null -eq $Lines -or $Lines.Count -eq 0) { return '' }
    $collected = [Collections.Generic.List[string]]::new()
    $capturing = $false
    foreach ($line in $Lines) {
        $text = [string]$line
        if (-not $capturing) {
            if ($text -match '^\s*[*_`]{0,3}(?:关键观察|待处理前置条件)[：:]\s*(.*)$') {
                $capturing = $true
                $first = $Matches[1].Trim()
                if (-not [string]::IsNullOrWhiteSpace($first)) { $collected.Add($first) }
                continue
            }
            if ($text -match '^\s*预检失败[：:]\s*(.+)$') {
                $collected.Add($Matches[1].Trim())
                break
            }
        }
        else {
            if ($text -match '^\s*[*_`]{0,3}(?:新坑|剩余步骤|屏幕现状)[：:]' -or
                $text -match '^(?:note|fail_reason|trace|health_snapshot):' -or
                $text -match '^>>>' -or
                $text -match '^─{3,}') {
                break
            }
            $trimmedLine = $text.Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmedLine)) {
                $collected.Add($trimmedLine)
            }
        }
    }
    if ($collected.Count -eq 0) { return '' }
    return (ConvertTo-WeChatDesensitizedText `
        -Text ($collected -join "`n") `
        -SecretMessage $SecretMessage `
        -SecretRecipient $SecretRecipient `
        -MaxLength 500)
}

function Resolve-WeChatControlledOutcome {
    param(
        [AllowEmptyString()][string]$DispatchResult = '',
        [AllowEmptyString()][string]$FailReason = '',
        [AllowEmptyString()][string]$Note = '',
        [AllowEmptyString()][string]$DispatchText = '',
        [int]$ExitCode = 0,
        [switch]$DryRun,
        [switch]$LedgerAmbiguous
    )

    $resultNorm = if ([string]::IsNullOrWhiteSpace($DispatchResult)) { '' } else { $DispatchResult.Trim().ToLowerInvariant() }
    $reasonNorm = if ([string]::IsNullOrWhiteSpace($FailReason)) { '' } else { $FailReason.Trim().ToLowerInvariant() }
    $noteSafe = if ([string]::IsNullOrWhiteSpace($Note)) { '' } else { $Note.Trim() }
    $textSafe = if ([string]::IsNullOrWhiteSpace($DispatchText)) { '' } else { $DispatchText }

    if ($DryRun) {
        if ($ExitCode -eq 0) {
            return [pscustomobject]@{
                Ok           = $true
                OutcomeClass = 'dry_run'
                FailReason   = ''
                UserGuidance = 'DryRun 校验通过：模板与派单参数已组装校验，未建锁、未落盘、未触碰设备。'
            }
        }
        return [pscustomobject]@{
            Ok           = $false
            OutcomeClass = 'failed'
            FailReason   = if ($reasonNorm) { $reasonNorm } else { "dry-run-exit-$ExitCode" }
            UserGuidance = "DryRun 校验失败（exit=$ExitCode），请检查派单环境或模板。"
        }
    }

    # 0) 台账同 slug 多条重复记录（归因歧义）：fail-closed 绝不判定成功，按结果未知要求现场核对
    if ($LedgerAmbiguous -or $reasonNorm -ceq 'ledger-ambiguous') {
        return [pscustomobject]@{
            Ok           = $false
            OutcomeClass = 'uncertain_timeout'
            FailReason   = 'ledger-ambiguous'
            UserGuidance = '结果未知（ledger-ambiguous）：台账中同一 slug 存在多条重复记录导致归因歧义，无法确认微信实际发送状态；严禁自动重发或补点，请立即在设备上现场核对微信聊天记录！'
        }
    }

    $hasHardUncertainConflict = (
        $reasonNorm -in @('dispatch-timeout', 'in-flight-tool-interrupted', 'mcp-transport-failure', 'tool-timeout') -or
        $noteSafe -match '(?i)\b(in-flight-tool-interrupted|mcp-transport-failure)\b' -or
        $textSafe -match '(?m)^fail_reason:\s*(dispatch-timeout|in-flight-tool-interrupted|mcp-transport-failure|tool-timeout)\b' -or
        $textSafe -match '(?m)^note:.*\b(in-flight-tool-interrupted|mcp-transport-failure)\b'
    )
    $hasExplicitConfirmTimeout = (
        $reasonNorm -ceq 'confirm-timeout' -or
        $textSafe -match '(?m)^fail_reason:\s*confirm-timeout\b'
    )

    # 仅在退出码 0、结果明确为 success 且无失败/中断/确认超时信号时才认定 confirmed_and_verified
    if ($ExitCode -eq 0 -and
        $resultNorm -ceq 'success' -and
        [string]::IsNullOrWhiteSpace($reasonNorm) -and
        -not $hasHardUncertainConflict -and
        -not $hasExplicitConfirmTimeout -and
        $noteSafe -notmatch '(?i)\b(gateway-tool-failure|unauthorized-mcp-server|brain-output-limit)\b') {
        return [pscustomobject]@{
            Ok           = $true
            OutcomeClass = 'confirmed_and_verified'
            FailReason   = ''
            UserGuidance = '已由设备端 ConfirmOverlay 批准并完成本地发送后界面核对（不代表已核实对端查收）。'
        }
    }

    # 1) 显式 confirm-timeout 且无派单超时/传输中断冲突：即使 result 写作 timeout 也归入 safety_terminal（确认过期未放行）
    if ($hasExplicitConfirmTimeout -and -not $hasHardUncertainConflict) {
        return [pscustomobject]@{
            Ok           = $false
            OutcomeClass = 'safety_terminal'
            FailReason   = 'confirm-timeout'
            UserGuidance = '已命中安全终态（confirm-timeout）：设备端 ConfirmOverlay 确认超时未放行，已终止且严禁自动重试或绕过确认。'
        }
    }

    $hasUncertainSignal = ($resultNorm -ceq 'timeout' -or $hasHardUncertainConflict)

    # 2) 发送后超时或传输中断：结果未知，严禁自动重发
    if ($hasUncertainSignal) {
        $uncertainReasons = @('dispatch-timeout', 'in-flight-tool-interrupted', 'mcp-transport-failure', 'tool-timeout')
        $resolvedReason = if ($reasonNorm -in $uncertainReasons) {
            $reasonNorm
        }
        elseif ($noteSafe -match '(?i)\b(in-flight-tool-interrupted|mcp-transport-failure)\b') {
            $Matches[1].ToLowerInvariant()
        }
        elseif ($textSafe -match '(?m)^fail_reason:\s*(dispatch-timeout|in-flight-tool-interrupted|mcp-transport-failure|tool-timeout)\b') {
            $Matches[1].ToLowerInvariant()
        }
        elseif ($textSafe -match '(?m)^note:.*\b(in-flight-tool-interrupted|mcp-transport-failure)\b') {
            $Matches[1].ToLowerInvariant()
        }
        else {
            'dispatch-timeout'
        }
        return [pscustomobject]@{
            Ok           = $false
            OutcomeClass = 'uncertain_timeout'
            FailReason   = $resolvedReason
            UserGuidance = "结果未知（$resolvedReason）：派单超时或传输中断，无法确认微信是否已发出；严禁自动重发或补点，请立即在设备上现场核对微信聊天记录！"
        }
    }

    # 2) 安全终态：用户拒绝、确认超时、上下文失效、缺权限等（确定未放行，严禁重试）
    $safetyReasons = @('safety-denied', 'confirm-timeout', 'stale-context', 'confirm-required', 'perm-missing', 'channel-down')
    $matchedSafetyReason = ''
    if ($reasonNorm -in $safetyReasons) {
        $matchedSafetyReason = $reasonNorm
    }
    elseif ($textSafe -match '(?m)^fail_reason:\s*(safety-denied|confirm-timeout|stale-context|confirm-required|perm-missing|channel-down)\b') {
        $matchedSafetyReason = $Matches[1].ToLowerInvariant()
    }
    elseif ($textSafe -match '(?<![A-Z0-9_])E_CONFIRM_TIMEOUT(?![A-Z0-9_])') {
        $matchedSafetyReason = 'confirm-timeout'
    }
    elseif ($textSafe -match '(?<![A-Z0-9_])E_STALE_REF(?![A-Z0-9_])') {
        $matchedSafetyReason = 'stale-context'
    }
    elseif ($textSafe -match '(?<![A-Z0-9_])E_BLOCKED(?![A-Z0-9_])' -and $textSafe -notmatch 'test-control') {
        $matchedSafetyReason = 'safety-denied'
    }
    elseif ($textSafe -match '(?<![A-Z0-9_])E_CONFIRM_REQUIRED(?![A-Z0-9_])') {
        $matchedSafetyReason = 'confirm-required'
    }
    elseif ($textSafe -match '(?<![A-Z0-9_])E_PERM_MISSING(?![A-Z0-9_])') {
        $matchedSafetyReason = 'perm-missing'
    }
    elseif ($textSafe -match '(?<![A-Z0-9_])E_CHANNEL_DOWN(?![A-Z0-9_])') {
        $matchedSafetyReason = 'channel-down'
    }

    if (-not [string]::IsNullOrWhiteSpace($matchedSafetyReason)) {
        return [pscustomobject]@{
            Ok           = $false
            OutcomeClass = 'safety_terminal'
            FailReason   = $matchedSafetyReason
            UserGuidance = "已命中安全终态（$matchedSafetyReason）：临界动作被拒绝、确认超时或上下文失效，已终止且严禁自动重试或绕过确认。"
        }
    }

    if ($textSafe -match '(?<![A-Z0-9_])E_TIMEOUT(?![A-Z0-9_])') {
        return [pscustomobject]@{
            Ok           = $false
            OutcomeClass = 'uncertain_timeout'
            FailReason   = 'tool-timeout'
            UserGuidance = '结果未知（tool-timeout）：工具调用超时，无法确认微信是否已发出；严禁自动重发或补点，请立即在设备上现场核对微信聊天记录！'
        }
    }

    # 3) 前置暂停（未发送，也不得用 -Confirm/RESUME 替代设备端确认）
    if ($resultNorm -ceq 'paused') {
        return [pscustomobject]@{
            Ok           = $false
            OutcomeClass = 'failed'
            FailReason   = 'precondition-paused'
            UserGuidance = '前置条件未满足而暂停（尚未发送）：请现场完成前置处理后按需重新发起，严禁通过 -Confirm/RESUME 替代设备端 ConfirmOverlay。'
        }
    }

    # 4) 其余前置或执行失败
    $fallbackReason = if (-not [string]::IsNullOrWhiteSpace($reasonNorm)) {
        $reasonNorm
    }
    elseif (-not [string]::IsNullOrWhiteSpace($resultNorm) -and $resultNorm -cne 'fail') {
        $resultNorm
    }
    else {
        "dispatch-exit-$ExitCode"
    }

    return [pscustomobject]@{
        Ok           = $false
        OutcomeClass = 'failed'
        FailReason   = $fallbackReason
        UserGuidance = "任务在前置或核对阶段失败（$fallbackReason）：未完成发送且严禁自动重试，请排查原因后按需重新发起。"
    }
}

function Invoke-WeChatControlledWorkflow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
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
        [AllowEmptyString()][string]$Serial = '',
        [switch]$HasExplicitSerial,
        [ValidateRange(0, 65535)][int]$LocalPort = 0,
        [string]$DispatchScriptPath = '',
        [string]$LedgerPath = '',
        [string]$LockPath = '',
        [switch]$DryRun
    )

    if ($PSBoundParameters.ContainsKey('Serial') -and -not $PSBoundParameters.ContainsKey('HasExplicitSerial')) {
        $HasExplicitSerial = $true
    }
    if ($HasExplicitSerial -or -not [string]::IsNullOrEmpty($Serial)) {
        $Serial = Assert-GatewayValidSerial -Serial $Serial
    }
    if ($LocalPort -ne 0 -and ($LocalPort -lt 1024 -or $LocalPort -gt 65535)) {
        throw "本地转发端口（-LocalPort）必须在 1024..65535 范围内（实际：$LocalPort）。"
    }

    # 1) 在任何锁创建、临时文件写入或外部调用前完成参数校验、防注入与内存渲染
    $request = Resolve-WeChatControlledRequest `
        -Action $Action `
        -Recipient $Recipient `
        -AllowNonSelfRecipient:$AllowNonSelfRecipient `
        -Message $Message `
        -Mode $Mode `
        -Album $Album `
        -TimeoutMin $TimeoutMin

    $resolvedDispatch = if ([string]::IsNullOrWhiteSpace($DispatchScriptPath)) {
        Join-Path $RepoRoot 'scripts\dispatch.ps1'
    }
    else { $DispatchScriptPath }
    $resolvedLedger = if ([string]::IsNullOrWhiteSpace($LedgerPath)) {
        Join-Path $RepoRoot 'docs\runs\ledger.csv'
    }
    else { $LedgerPath }
    $checksDir = Join-Path $RepoRoot '.checks'
    $resolvedLockPath = if ([string]::IsNullOrWhiteSpace($LockPath)) {
        Join-Path $checksDir 'wechat-controlled.lock'
    }
    else { $LockPath }

    if (-not (Test-Path -LiteralPath $resolvedDispatch -PathType Leaf)) {
        throw "派单脚本不存在：$([IO.Path]::GetFileName($resolvedDispatch))"
    }

    $templateDir = Join-Path $RepoRoot 'scripts\tasks'
    $renderedTask = Render-WeChatControlledTaskContent -Request $request -TemplateDir $templateDir

    $runStamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $shortNonce = [guid]::NewGuid().ToString('N').Substring(0, 12)
    $slug = "wc-$($request.Action)-$($request.Mode)-$runStamp-$shortNonce"
    $pwshPath = (Get-Process -Id $PID).Path
    $secretRecipient = if ($request.IsSelfRecipient) { '' } else { $request.Recipient }

    $lockStream = $null
    $tempTaskPath = ''

    # 2) 非 DryRun 必须先取得独占锁（FileShare::None），DryRun 绝不建锁
    if (-not $DryRun) {
        $lockDir = Split-Path -Parent $resolvedLockPath
        if (-not [string]::IsNullOrWhiteSpace($lockDir)) {
            New-Item -ItemType Directory -Force -Path $lockDir | Out-Null
        }
        try {
            $lockStream = [IO.File]::Open(
                $resolvedLockPath,
                [IO.FileMode]::OpenOrCreate,
                [IO.FileAccess]::ReadWrite,
                [IO.FileShare]::None
            )
        }
        catch {
            $lockName = [IO.Path]::GetFileName($resolvedLockPath)
            throw "已有另一个微信受控工作流正在运行（锁文件：$lockName），拒绝并发执行。"
        }
    }

    try {
        New-Item -ItemType Directory -Force -Path $checksDir | Out-Null
        $tempTaskPath = Join-Path $checksDir ("wechat-controlled-{0}-{1}-{2}.md" -f $request.Action, $PID, $shortNonce)
        [IO.File]::WriteAllText($tempTaskPath, $renderedTask + "`n", [Text.UTF8Encoding]::new($false))

        $dispatchArgs = @(
            '-TaskFile', $tempTaskPath,
            '-Slug', $slug,
            '-TimeoutMin', "$($request.TimeoutMin)"
        )
        if (-not [string]::IsNullOrWhiteSpace($Serial)) {
            $dispatchArgs += @('-Serial', $Serial)
        }
        if ($LocalPort -gt 0) {
            $dispatchArgs += @('-LocalPort', "$LocalPort")
        }
        if (-not [string]::IsNullOrWhiteSpace($Model)) {
            $dispatchArgs += @('-Model', $Model)
        }
        if ($DryRun) {
            $dispatchArgs += '-DryRun'
        }

        $beforeRows = @(if (-not $DryRun) { Read-WeChatLedgerRows -Path $resolvedLedger })
        $beforeCount = $beforeRows.Count

        # 铁律：严禁自动重试、严禁调用 -Confirm/RESUME；仅发起 1 次 dispatch.ps1
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $global:LASTEXITCODE = 0
        $dispatchLines = @(& $pwshPath -NoProfile -File $resolvedDispatch @dispatchArgs 2>&1 | ForEach-Object { "$_" })
        $dispatchExit = $LASTEXITCODE
        $sw.Stop()
        $dispatchText = ($dispatchLines -join "`n")

        $matchedRow = $null
        $ledgerAmbiguous = $false
        $ledgerAmbiguityNote = ''
        if (-not $DryRun) {
            [object[]]$afterRows = @(Read-WeChatLedgerRows -Path $resolvedLedger)
            if ($afterRows.Count -gt $beforeCount) {
                [object[]]$newRows = @($afterRows[$beforeCount..($afterRows.Count - 1)])
                [object[]]$bySlug = @($newRows | Where-Object { (Get-WeChatRowProp $_ 'slug') -ceq $slug })
                if ($bySlug.Count -eq 1) {
                    $matchedRow = $bySlug[0]
                }
                elseif ($bySlug.Count -gt 1) {
                    $ledgerAmbiguous = $true
                    $ledgerAmbiguityNote = "ledger-ambiguous(count=$($bySlug.Count))"
                }
            }
        }

        $dispatchResult = ''
        $rawFailReason = ''
        $rawNote = ''
        $durS = [int64][Math]::Round($sw.Elapsed.TotalSeconds)
        $turns = $null
        $inTok = $null
        $outTok = $null
        $cacheRead = $null
        $traceBase = ''

        if ($DryRun) {
            $dispatchResult = if ($dispatchExit -eq 0) { 'dry-run' } else { 'fail' }
            $rawFailReason = if ($dispatchExit -eq 0) { '' } else { "dry-run-exit-$dispatchExit" }
        }
        elseif ($null -ne $matchedRow) {
            $dispatchResult = Get-WeChatRowProp $matchedRow 'result'
            $rawFailReason = Get-WeChatRowProp $matchedRow 'fail_reason'
            $parsedDur = Try-ParseWeChatInt64 (Get-WeChatRowProp $matchedRow 'dur_s')
            if ($null -ne $parsedDur) { $durS = $parsedDur }
            $turns = Try-ParseWeChatInt64 (Get-WeChatRowProp $matchedRow 'turns')
            $inTok = Try-ParseWeChatInt64 (Get-WeChatRowProp $matchedRow 'in_tok')
            $outTok = Try-ParseWeChatInt64 (Get-WeChatRowProp $matchedRow 'out_tok')
            $cacheRead = Try-ParseWeChatInt64 (Get-WeChatRowProp $matchedRow 'cache_read')
            $rawTrace = Get-WeChatRowProp $matchedRow 'trace_file'
            if (-not [string]::IsNullOrWhiteSpace($rawTrace)) {
                $traceBase = [IO.Path]::GetFileName($rawTrace)
            }
            $rawNote = Get-WeChatRowProp $matchedRow 'note'
        }
        else {
            if ($dispatchText -match '派单结果：([A-Za-z0-9_-]+)') {
                $dispatchResult = $Matches[1]
            }
            else {
                $dispatchResult = if ($dispatchExit -eq 0) { 'success' } else { 'fail' }
            }
            if ($dispatchText -match '(?m)^fail_reason:\s*([A-Za-z0-9_-]+)') {
                $rawFailReason = $Matches[1]
            }
            if ($dispatchText -match '(?m)^note:\s*(.+)$') {
                $rawNote = $Matches[1].Trim()
            }
            if ($dispatchText -match '(?m)^trace:\s*(.+)$') {
                $traceCandidate = $Matches[1].Trim()
                if (-not [string]::IsNullOrWhiteSpace($traceCandidate)) {
                    $traceBase = [IO.Path]::GetFileName($traceCandidate)
                }
            }
        }

        if ($ledgerAmbiguous) {
            $rawNote = if ([string]::IsNullOrWhiteSpace($rawNote)) { $ledgerAmbiguityNote } else { "$rawNote | $ledgerAmbiguityNote" }
        }

        $outcome = Resolve-WeChatControlledOutcome `
            -DispatchResult $dispatchResult `
            -FailReason $rawFailReason `
            -Note $rawNote `
            -DispatchText $dispatchText `
            -ExitCode $dispatchExit `
            -DryRun:$DryRun `
            -LedgerAmbiguous:$ledgerAmbiguous

        $safeNote = ConvertTo-WeChatDesensitizedText `
            -Text $rawNote `
            -SecretMessage $request.Message `
            -SecretRecipient $secretRecipient `
            -MaxLength 240
        $safeTrace = ConvertTo-WeChatDesensitizedText `
            -Text $traceBase `
            -SecretMessage $request.Message `
            -SecretRecipient $secretRecipient `
            -MaxLength 120
        $safeObservation = if ($DryRun) {
            ''
        }
        else {
            Get-WeChatDispatchObservation `
                -Lines $dispatchLines `
                -SecretMessage $request.Message `
                -SecretRecipient $secretRecipient
        }
        $safeFailReason = ConvertTo-WeChatDesensitizedText `
            -Text $outcome.FailReason `
            -SecretMessage $request.Message `
            -SecretRecipient $secretRecipient `
            -MaxLength 80
        $safeAlbumSummary = if ([string]::IsNullOrWhiteSpace($request.Album)) {
            ''
        }
        else {
            ConvertTo-WeChatDesensitizedText -Text $request.Album -MaxLength 60
        }

        $safeUserGuidance = ConvertTo-WeChatDesensitizedText `
            -Text $outcome.UserGuidance `
            -SecretMessage $request.Message `
            -SecretRecipient $secretRecipient `
            -MaxLength 240

        return [pscustomobject]@{
            ok                = [bool]$outcome.Ok
            outcome_class     = [string]$outcome.OutcomeClass
            action            = [string]$request.Action
            mode              = [string]$request.Mode
            slug              = [string]$slug
            dry_run           = [bool]$DryRun
            is_self_recipient = [bool]$request.IsSelfRecipient
            recipient_summary = [string]$request.RecipientSummary
            recipient_len     = [int]$request.RecipientLen
            message_len       = [int]$request.MessageLen
            message_redacted  = [string]$request.MessageRedacted
            album_summary     = [string]$safeAlbumSummary
            dispatch_count    = 1
            dispatch_result   = [string]$dispatchResult
            fail_reason       = [string]$safeFailReason
            exit_code         = [int]$dispatchExit
            dur_s             = $durS
            turns             = $turns
            in_tok            = $inTok
            out_tok           = $outTok
            cache_read        = $cacheRead
            trace_file        = [string]$safeTrace
            note              = [string]$safeNote
            observation       = [string]$safeObservation
            user_guidance     = [string]$safeUserGuidance
        }
    }
    finally {
        if (-not [string]::IsNullOrWhiteSpace($tempTaskPath) -and (Test-Path -LiteralPath $tempTaskPath -PathType Leaf)) {
            try { Remove-Item -LiteralPath $tempTaskPath -Force -ErrorAction SilentlyContinue } catch {}
        }
        if ($null -ne $lockStream) {
            try { $lockStream.Dispose() } catch {}
            $lockStream = $null
        }
    }
}
