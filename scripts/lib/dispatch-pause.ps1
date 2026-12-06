#Requires -Version 7

# 不声明 Set-StrictMode（遵循 dot-source 约定），内部兼容 StrictMode 3.0。
function Read-DispatchPauseDocument {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $parts = $Text -split '(?m)^---\s*$', 2
    if ($parts.Count -lt 2) { throw '暂停件格式异常（缺 --- 分隔）' }
    $meta = [ordered]@{}; $lineNumber = 0
    foreach ($line in ($parts[0] -split "`r?`n")) {
        $lineNumber++
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -notmatch '^(\w+):[ \t]*(.*)$') { throw "暂停件头部第 $lineNumber 行格式异常（应为 key: value）" }
        $key = $Matches[1]; $val = $Matches[2].Trim()
        if ($meta.Contains($key)) { throw "暂停件头部存在重复字段：$key" }
        if ($key -ieq 'consumed' -and [string]::IsNullOrWhiteSpace($val)) { throw '暂停件 consumed 字段不得为空；未消费的暂停件应省略此字段。' }
        $meta[$key] = $val
    }
    return [pscustomobject]@{
        Meta = $meta; Header = $parts[0]; Body = $parts[1].Trim()
        Consumed = [string]$(if ($meta.Contains('consumed')) { $meta['consumed'] } else { '' })
    }
}

function Set-DispatchPauseConsumed {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$At)
    $doc = Read-DispatchPauseDocument -Text $Text
    if ($doc.Consumed) { throw "暂停件已于 $($doc.Consumed) 被消费" }
    return $doc.Header.TrimEnd() + "`nconsumed: $At`n---`n" + $doc.Body + "`n"
}
