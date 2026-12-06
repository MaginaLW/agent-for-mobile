#Requires -Version 7
# 台账表头、原子并发写入、终态正则与失败归因（dispatch 与 P0 runner 共用）。

$script:P0AwaitConfirmPattern = '(?m)^[ \t]*[*_`]{0,3}\[AWAIT_CONFIRM\]'
$P0LedgerHeader = 'time,slug,leg,brain,model,turns,in_tok,out_tok,cache_read,cache_write,cost_usd,dur_s,result,session_id,trace_file,note,fail_reason'

function Get-P0FinalVerdictPattern {
    param([Parameter(Mandatory)][ValidateSet('成功', '失败')][string]$Outcome)
    return "(?m)^[ \t]*[*_``]{0,3}结果[：:][ \t]*$Outcome"
}

function ConvertTo-P0CsvField {
    param([AllowEmptyString()][AllowNull()][object]$Value)
    $text = if ($null -eq $Value) { '' } else { [Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture) }
    if ($text -match '^[\s\p{Cf}]*[=+\-@]') { $text = "'$text" }
    if ($text -match '[",\r\n]') { return '"' + $text.Replace('"', '""') + '"' }
    return $text
}

function Assert-P0LedgerCsvContract {
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes, [Parameter(Mandatory)][string]$LedgerPath)
    if ($Bytes.Length -eq 0) { return '' }
    foreach ($bom in @([byte[]](0xEF,0xBB,0xBF), [byte[]](0xFF,0xFE), [byte[]](0xFE,0xFF), [byte[]](0xFF,0xFE,0,0), [byte[]](0,0,0xFE,0xFF))) {
        if ($Bytes.Length -ge $bom.Length) {
            $hit = $true
            for ($i = 0; $i -lt $bom.Length; $i++) { if ($Bytes[$i] -ne $bom[$i]) { $hit = $false; break } }
            if ($hit) { throw "台账必须是无 BOM 的 UTF-8，拒绝混合编码：$LedgerPath" }
        }
    }
    try { $text = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes) }
    catch { throw "台账不是严格 UTF-8，拒绝追加：$LedgerPath" }
    if (-not $text.EndsWith("`n", [StringComparison]::Ordinal)) { throw "台账尾部不是完整换行记录，拒绝追加：$LedgerPath" }
    $header = $text.Substring(0, $text.IndexOf("`n", [StringComparison]::Ordinal)).TrimEnd("`r")
    if ($header -cne $P0LedgerHeader) { throw "台账表头与当前契约不一致，拒绝追加：$LedgerPath" }

    $counts = [Collections.Generic.List[int]]::new()
    $fc = 1; $atStart = $true; $inQ = $false; $closedQ = $false
    for ($i = 0; $i -lt $text.Length; $i++) {
        $ch = $text[$i]
        if ($inQ) {
            if ($ch -eq '"') { if ($i + 1 -lt $text.Length -and $text[$i + 1] -eq '"') { $i++ } else { $inQ = $false; $closedQ = $true } }
            continue
        }
        if ($ch -eq "`r") {
            if ($i + 1 -ge $text.Length -or $text[$i + 1] -ne "`n") { throw "台账含裸 CR，拒绝追加：$LedgerPath" }
            continue
        }
        if ($ch -eq ',') { $fc++; $atStart = $true; $closedQ = $false; continue }
        if ($ch -eq "`n") { $counts.Add($fc); $fc = 1; $atStart = $true; $closedQ = $false; continue }
        if ($closedQ) { throw "台账引号字段闭合后含非法字符，拒绝追加：$LedgerPath" }
        if ($ch -eq '"') {
            if (-not $atStart) { throw "台账未转义引号，拒绝追加：$LedgerPath" }
            $inQ = $true; continue
        }
        $atStart = $false
    }
    if ($inQ -or $closedQ -or $fc -ne 1 -or -not $atStart) { throw "台账尾行不完整，拒绝追加：$LedgerPath" }
    if ($counts.Count -lt 1 -or $counts[0] -ne 17) { throw "台账表头列数不为 17，拒绝追加：$LedgerPath" }
    $seen17 = $false
    for ($r = 1; $r -lt $counts.Count; $r++) {
        $c = $counts[$r]
        if ($c -eq 17) { $seen17 = $true }
        elseif ($c -ne 16) { throw "台账历史行列数非法（$c），拒绝追加：$LedgerPath" }
        elseif ($seen17) { throw "台账在 17 列新记录之后再次出现 16 列旧记录，拒绝追加：$LedgerPath" }
    }
    return $text
}

function Add-P0LedgerRow {
    param(
        [Parameter(Mandatory)][string]$LedgerPath, [Parameter(Mandatory)][string]$Slug, [Parameter(Mandatory)][int]$Leg,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Brain, [Parameter(Mandatory)][AllowEmptyString()][string]$Model,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Result,
        [AllowEmptyString()][string]$Turns = '', [AllowEmptyString()][string]$InTok = '', [AllowEmptyString()][string]$OutTok = '',
        [AllowEmptyString()][string]$CacheRead = '', [AllowEmptyString()][string]$CacheWrite = '', [AllowEmptyString()][string]$CostUsd = '',
        [AllowEmptyString()][string]$DurS = '', [AllowEmptyString()][string]$SessionId = '', [AllowEmptyString()][string]$TraceFile = '',
        [AllowEmptyString()][string]$Note = '', [AllowEmptyString()][string]$FailReason = ''
    )
    $dir = Split-Path -Parent $LedgerPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $fields = @((Get-Date -Format 's'), $Slug, $Leg, $Brain, $Model, $Turns, $InTok, $OutTok, $CacheRead, $CacheWrite, $CostUsd, $DurS, $Result, $SessionId, $TraceFile, $Note, $FailReason)
    $row = ($fields | ForEach-Object { ConvertTo-P0CsvField $_ }) -join ','
    $enc = [Text.UTF8Encoding]::new($false, $true)
    $lockPath = "$LedgerPath.write.lock"
    $tmp = "$LedgerPath.tmp.$PID.$([guid]::NewGuid().ToString('N'))"
    $wLock = $null
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($null -eq $wLock) {
            if (Test-Path -LiteralPath $lockPath) {
                $li = Get-Item -LiteralPath $lockPath -Force -ErrorAction Stop
                if ($li.PSIsContainer -or ($li.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "台账写锁路径不是普通文件：$lockPath" }
            }
            try { $wLock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
            catch [IO.IOException] {
                if ($sw.ElapsedMilliseconds -ge 10000) { throw "等待台账独占写锁超时（10000ms）：$LedgerPath" }
                Start-Sleep -Milliseconds 25
            }
        }
        [byte[]]$existingBytes = @()
        if (Test-Path -LiteralPath $LedgerPath -PathType Leaf) {
            $item = Get-Item -LiteralPath $LedgerPath -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "台账不得是 reparse point：$LedgerPath" }
            $existingBytes = [IO.File]::ReadAllBytes($LedgerPath)
        }
        try { $existing = Assert-P0LedgerCsvContract -Bytes $existingBytes -LedgerPath $LedgerPath }
        finally { if ($existingBytes.Length -gt 0) { [Array]::Clear($existingBytes, 0, $existingBytes.Length) } }
        $nl = [Environment]::NewLine
        $nextBytes = $enc.GetBytes($(if ($existing) { "$existing$row$nl" } else { "$P0LedgerHeader$nl$row$nl" }))
        try {
            $fs = [IO.File]::Open($tmp, 'CreateNew', 'Write', 'None')
            try { $fs.Write($nextBytes, 0, $nextBytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }
            [IO.File]::Move($tmp, $LedgerPath, $true)
        } finally { [Array]::Clear($nextBytes, 0, $nextBytes.Length) }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        if ($null -ne $wLock) { $wLock.Dispose() }
    }
}

function Get-P0AbortedLegFailReason {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Expected, [Parameter(Mandatory)][AllowEmptyString()][string]$Actual)
    if ([string]::IsNullOrWhiteSpace($Actual)) { return 'confirm-timeout' }
    switch ($Actual) {
        'timed_out' { return 'confirm-timeout' }
        'denied'    { return $(if ($Expected -ceq 'denied') { '' } else { 'safety-denied' }) }
        'allowed'   { return $(if ($Expected -ceq 'allowed') { '' } else { 'decision-mismatch' }) }
        'error'     { return 'confirm-error' }
        'dismissed' { return 'confirm-dismissed' }
        default     { return "confirm-$Actual" }
    }
}

function Get-FailReason {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Verdict, [AllowEmptyString()][string]$Subtype = '', [AllowEmptyString()][string]$TraceFile = '')
    if ($Verdict -in @('success', 'paused')) { return '' }
    switch ($Verdict) {
        'preflight-fail' { return 'preflight' }
        'timeout'        { return 'dispatch-timeout' }
        'step-cap'       { return 'step-cap' }
        'unparsed'       { return 'report-unparsed' }
    }
    $lastCode = ''; $lastChannel = ''
    if ($TraceFile -and (Test-Path -LiteralPath $TraceFile -PathType Leaf)) {
        $pat = '\\?"code\\?"\s*:\s*\\?"(E_[A-Z_]+)\\?"(?:.{0,400}?\\?"channel\\?"\s*:\s*\\?"([A-Za-z0-9_.\-]+)\\?")?'
        foreach ($line in (Get-Content -LiteralPath $TraceFile -Tail 200 -Encoding utf8)) {
            foreach ($m in [regex]::Matches($line, $pat)) { $lastCode = $m.Groups[1].Value; $lastChannel = $m.Groups[2].Value }
        }
    }
    if ($lastCode) {
        $map = @{
            E_STALE_REF = 'stale-context'; E_VERIFY_FAIL = 'verify-fail'; E_CONFIRM_TIMEOUT = 'confirm-timeout'
            E_CONFIRM_REQUIRED = 'confirm-required'; E_CHANNEL_DOWN = 'channel-down'; E_PERM_MISSING = 'perm-missing'
            E_NOT_FOUND = 'not-found'; E_TIMEOUT = 'tool-timeout'
        }
        if ($lastCode -ceq 'E_BLOCKED') { return $(if ($lastChannel -ceq 'test-control') { 'test-control-blocked' } else { 'safety-denied' }) }
        if ($map.ContainsKey($lastCode)) { return $map[$lastCode] }
        return $lastCode.ToLowerInvariant().Replace('_', '-')
    }
    if ($Subtype -and $Subtype -ne 'success') { return "executor-$Subtype" }
    return 'reported-fail'
}
