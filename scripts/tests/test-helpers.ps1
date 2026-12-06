#Requires -Version 7

$script:passed = 0

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-Contains([AllowEmptyString()][string]$Text, [string]$Needle, [string]$Message = '') {
    if (-not $Text.Contains($Needle, [StringComparison]::Ordinal)) {
        throw $(if ($Message) { $Message } else { "预期包含 '$Needle'" })
    }
}

function Assert-NotContains([AllowEmptyString()][string]$Text, [string]$Needle, [string]$Message = '') {
    if ($Text.Contains($Needle, [StringComparison]::Ordinal)) {
        throw $(if ($Message) { $Message } else { "不得包含 '$Needle'" })
    }
}

function Assert-Throws([scriptblock]$Body, [string]$ExpectedPattern = '') {
    $err = $null
    try { & $Body | Out-Null } catch { $err = $_ }
    Assert-True ($null -ne $err) "预期抛出异常 /$ExpectedPattern/，实际未抛出。"
    if ($ExpectedPattern) {
        Assert-True ($err.Exception.Message -match $ExpectedPattern) "异常消息不匹配 /$ExpectedPattern/：$($err.Exception.Message)"
    }
}

function Test-Case([string]$Name, [scriptblock]$Body) {
    try { & $Body; $script:passed++ }
    catch { throw "用例 $Name 失败：$($_.Exception.Message)" }
}

function Read-JsonlLog([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    return @(Get-Content -LiteralPath $Path -Encoding utf8 | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_ | ConvertFrom-Json })
}

function New-TestScratchDir([string]$BaseDir, [string]$Prefix) {
    $dir = Join-Path $BaseDir ("$Prefix-" + [guid]::NewGuid().ToString('N').Substring(0, 12))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    return $dir
}

function Save-TestEnv([string[]]$Names) {
    $map = @{}
    foreach ($n in $Names) { $map[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }
    return $map
}

function Restore-TestEnv([hashtable]$Saved) {
    foreach ($k in $Saved.Keys) { [Environment]::SetEnvironmentVariable($k, $Saved[$k], 'Process') }
}

function Get-CheckAst([string]$CheckPath) {
    $errs = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($CheckPath, [ref]$null, [ref]$errs)
    Assert-True ($errs.Count -eq 0) 'check.ps1 语法解析失败。'
    return $ast
}

function Import-AstFunction($Ast, [string]$Name) {
    $fn = @($Ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $Name }, $true))
    Assert-True ($fn.Count -eq 1) "函数缺失或重复：$Name"
    return [scriptblock]::Create($fn[0].Extent.Text)
}

function Get-CheckBlock($Ast, [string]$Name) {
    $cmds = @($Ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Invoke-Check' }, $true) |
        Where-Object { $_.CommandElements.Count -eq 3 -and $_.CommandElements[1] -is [Management.Automation.Language.StringConstantExpressionAst] -and $_.CommandElements[1].Value -ceq $Name })
    Assert-True ($cmds.Count -eq 1) "检查块缺失或重复：$Name"
    $src = $cmds[0].CommandElements[2].Extent.Text
    return [scriptblock]::Create($src.Substring(1, $src.Length - 2))
}
